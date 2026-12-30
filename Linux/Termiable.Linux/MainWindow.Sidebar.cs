using Termiable.Core.Agents;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux;

internal sealed partial class MainWindow
{
    private nint sidebarColumnRoot;
    private nint sidebarVerticalPaned;
    private nint sidebarMachineBadge;
    private nint sidebarNewBtn;
    private nint sidebarTopSlot;
    private nint sidebarTopKeeper;
    private nint projectsTreeScroll;
    private nint sidebarTreeBox;
    private readonly HashSet<nint> retainedSidebarWidgets = [];

    // Persistent Bottom Running Agents Panel
    private nint agentsPanelRoot;
    private nint agentsCountBadge;
    private nint agentsSortBtn;
    private nint agentsListScroll;
    private nint agentsListBox;

    private readonly HashSet<SidebarAgentGroupKind> collapsedAgentGroups = [];
    private IReadOnlyList<LiveAgentEntry> currentAgentShortcutEntries = [];
    private string lastAgentsRenderSignature = "";
    private bool suppressAgentsPanedCallback;

    private void BuildSidebarColumn()
    {
        sidebarColumnRoot = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-sidebar");
        LinuxNative.tl_gtk_widget_set_size_request(sidebarColumnRoot, 252, -1);
        LinuxNative.tl_gtk_widget_set_expand(sidebarColumnRoot, 0, 1);

        // 1. Sidebar Header Bar: ☰ toggle + uppercase tracked monospaced active machine badge + '+ New' menu
        var headerBar = GtkUi.Box(vertical: false, spacing: 6, cssClass: "tl-toolbar");
        var toggleBtn = GtkUi.Button("☰", ToggleSidebar, "Toggle Sidebar (Ctrl+B)", "tl-btn-flat");
        sidebarMachineBadge = GtkUi.Label("LOCAL", cssClass: "tl-machine-badge", ellipsize: true);
        LinuxNative.tl_gtk_widget_set_expand(sidebarMachineBadge, 1, 0);

        sidebarNewBtn = GtkUi.Button("+ Nouveau", () => ShowSidebarCreateMenu(sidebarNewBtn), "Créer un espace, un projet, un dossier ou un terminal", "tl-btn-primary tl-small");

        LinuxNative.tl_gtk_box_append(headerBar, toggleBtn);
        LinuxNative.tl_gtk_box_append(headerBar, sidebarMachineBadge);
        LinuxNative.tl_gtk_box_append(headerBar, sidebarNewBtn);
        LinuxNative.tl_gtk_box_append(sidebarColumnRoot, headerBar);

        // 2. Top Slot: switches cleanly between Scoped Project Tree and CTO Sidebar
        sidebarTopKeeper = GtkUi.Box(vertical: true, spacing: 0);
        LinuxNative.tl_gtk_widget_set_visible(sidebarTopKeeper, 0);
        LinuxNative.tl_gtk_box_append(sidebarColumnRoot, sidebarTopKeeper);

        sidebarTreeBox = GtkUi.Box(vertical: true, spacing: 4);
        LinuxNative.tl_gtk_widget_set_margins(sidebarTreeBox, 8, 10, 8, 8);
        projectsTreeScroll = GtkUi.Scrolled(sidebarTreeBox, hPolicy: 1, vPolicy: 0, hexpand: true, vexpand: true);
        RetainSidebarWidget(projectsTreeScroll);

        sidebarTopSlot = GtkUi.Box(vertical: true, spacing: 0);
        LinuxNative.tl_gtk_widget_set_expand(sidebarTopSlot, 1, 1);
        LinuxNative.tl_gtk_box_append(sidebarTopSlot, projectsTreeScroll);

        // 3. Persistent Bottom Running Agents Panel
        agentsPanelRoot = GtkUi.Box(vertical: true, spacing: 0, cssClass: "tl-agents-panel");
        var agentsHeader = GtkUi.Box(vertical: false, spacing: 6, cssClass: "tl-toolbar");
        LinuxNative.tl_gtk_widget_set_size_request(agentsHeader, -1, 34);
        LinuxNative.tl_gtk_box_append(agentsHeader, GtkUi.Label("AGENTS", cssClass: "tl-section-title"));

        agentsCountBadge = GtkUi.Label("0", cssClass: "tl-pill tl-mono");
        LinuxNative.tl_gtk_box_append(agentsHeader, agentsCountBadge);

        var agSpacer = GtkUi.Box(false);
        LinuxNative.tl_gtk_widget_set_expand(agSpacer, 1, 0);
        LinuxNative.tl_gtk_box_append(agentsHeader, agSpacer);

        agentsSortBtn = GtkUi.Button(
            AgentsSortButtonLabel(),
            () =>
            {
                state.Preferences.SidebarAgentsSortRecent = !state.Preferences.SidebarAgentsSortRecent;
                LinuxNative.tl_gtk_button_set_label(agentsSortBtn, AgentsSortButtonLabel());
                MarkWorkspaceDirty();
                RefreshRunningAgentsPanel(forceRebuild: true);
            },
            tooltip: "Toggle Group by state vs Sort by recent activity",
            cssClass: "tl-btn-flat tl-small");
        LinuxNative.tl_gtk_box_append(agentsHeader, agentsSortBtn);
        LinuxNative.tl_gtk_box_append(agentsPanelRoot, agentsHeader);

        agentsListBox = GtkUi.Box(vertical: true, spacing: 4);
        LinuxNative.tl_gtk_widget_set_margins(agentsListBox, 6, 6, 6, 6);
        agentsListScroll = GtkUi.Scrolled(agentsListBox, hPolicy: 1, vPolicy: 0, hexpand: true, vexpand: true);
        LinuxNative.tl_gtk_box_append(agentsPanelRoot, agentsListScroll);

        // Resizable vertical paned between Scoped Tree and Running Agents Panel
        sidebarVerticalPaned = LinuxNative.tl_gtk_paned_new(1);
        LinuxNative.tl_gtk_widget_set_expand(sidebarVerticalPaned, 1, 1);
        LinuxNative.tl_gtk_paned_set_children(
            sidebarVerticalPaned,
            sidebarTopSlot,
            agentsPanelRoot,
            resizeStart: 1,
            shrinkStart: 0,
            resizeEnd: 0,
            shrinkEnd: 0);

        var onAgentsPosChanged = GtkUi.Pin<LinuxNative.IntCb>((_, pos) =>
        {
            if (suppressAgentsPanedCallback || disposed || currentAgentShortcutEntries.Count == 0)
                return;

            var totalH = LinuxNative.tl_gtk_widget_get_height(sidebarVerticalPaned);
            if (totalH > 120)
            {
                var panelH = Math.Clamp(totalH - pos, 90, 520);
                if (Math.Abs(state.Preferences.SidebarAgentsHeight - panelH) >= 4)
                {
                    state.Preferences.SidebarAgentsHeight = panelH;
                    MarkWorkspaceDirty();
                }
            }
        });
        LinuxNative.tl_gtk_paned_connect_position(sidebarVerticalPaned, onAgentsPosChanged, 0);

        LinuxNative.tl_gtk_box_append(sidebarColumnRoot, sidebarVerticalPaned);
    }

    public void ToggleSidebar()
    {
        state.Preferences.HideSidebar = !state.Preferences.HideSidebar;
        LinuxNative.tl_gtk_widget_set_visible(sidebarColumnRoot, state.Preferences.HideSidebar ? 0 : 1);
        MarkWorkspaceDirty();
    }

    private string AgentsSortButtonLabel() =>
        state.Preferences.SidebarAgentsSortRecent ? "⏱ Récent" : "▤ Par état";

    public string ActiveMachineDisplayName()
    {
        if (state.ActiveConnectionId is { } cid &&
            state.Connections.FirstOrDefault(c => c.Id == cid) is { } conn)
        {
            return conn.Name;
        }
        return "Local";
    }

    private void RetainSidebarWidget(nint widget)
    {
        if (widget == 0) return;
        if (retainedSidebarWidgets.Add(widget))
            LinuxNative.tl_gtk_widget_retain(widget);
    }

    private void MountActiveSidebarContent()
    {
        if (disposed || sidebarTopSlot == 0)
            return;

        LinuxNative.tl_gtk_widget_detach(projectsTreeScroll);
        LinuxNative.tl_gtk_box_append(sidebarTopKeeper, projectsTreeScroll);
        if (ctoSidebar is not null)
        {
            LinuxNative.tl_gtk_widget_detach(ctoSidebar.RootWidget);
            LinuxNative.tl_gtk_box_append(sidebarTopKeeper, ctoSidebar.RootWidget);
        }
        LinuxNative.tl_gtk_box_clear(sidebarTopSlot);

        if (activeView == WorkspaceViewKind.Cto)
        {
            var sb = EnsureCtoSidebar();
            sb.Refresh();
            LinuxNative.tl_gtk_widget_detach(sb.RootWidget);
            LinuxNative.tl_gtk_box_append(sidebarTopSlot, sb.RootWidget);
            for (var i = 0; i < WorkspaceTheme.MachineAccents.Length; i++)
                LinuxNative.tl_gtk_widget_remove_css_class(sidebarMachineBadge, $"tl-machine-accent-{i}");
            LinuxNative.tl_gtk_label_set_text(sidebarMachineBadge, "CTO");
        }
        else
        {
            LinuxNative.tl_gtk_widget_detach(projectsTreeScroll);
            LinuxNative.tl_gtk_box_append(sidebarTopSlot, projectsTreeScroll);
            RebuildSidebarHeaderAndTree();
        }
    }

    private void ShowSidebarCreateMenu(nint anchor)
    {
        if (activeView == WorkspaceViewKind.Cto)
        {
            var ctoItems = new List<(string Label, Action? Handler, bool Enabled)>
            {
                ("Nouveau projet vierge…", () => _ = EnsureCtoScope().CreateBlankProjectAsync(), true),
                ("Ajouter un dossier existant…", () => _ = EnsureCtoScope().AddExistingFolderAsync(), true),
                ("Importer un dossier de projets…", () => _ = EnsureCtoScope().ImportProjectsFolderAsync(), true)
            };
            GtkUi.ShowMenu(anchor, ctoItems);
            return;
        }

        var items = new List<(string Label, Action? Handler, bool Enabled)>
        {
            ("Nouvel espace…", () => _ = PromptCreateSpaceAsync(), true),
            ("Nouveau projet vierge…", () => _ = PromptCreateProjectAsync(null), true),
            ("Dossier existant…", () => _ = PromptAttachFolderAsync(null), true),
            ("Importer un dossier de projets…", () => _ = EnsureCtoScope().ImportProjectsFolderAsync(), state.ActiveConnectionId is null),
            ("---", null, false),
            ("Terminal", () => _ = CreateAndSelectSessionInteractiveAsync(null, null, false), true)
        };
        GtkUi.ShowMenu(anchor, items);
    }

    // =========================================================================
    // MACHINE-SCOPED SIDEBAR TREE RENDERING
    // =========================================================================

    public void RebuildSidebarHeaderAndTree()
    {
        if (disposed || sidebarTreeBox == 0)
            return;

        // 1. Update Active Machine Badge (LOCAL in #FA500F Spark or SSH machine name in accent)
        for (var i = 0; i < WorkspaceTheme.MachineAccents.Length; i++)
            LinuxNative.tl_gtk_widget_remove_css_class(sidebarMachineBadge, $"tl-machine-accent-{i}");

        if (state.ActiveConnectionId is { } activeConnId &&
            state.Connections.FindIndex(c => c.Id == activeConnId) is var connIdx && connIdx >= 0)
        {
            var conn = state.Connections[connIdx];
            LinuxNative.tl_gtk_label_set_text(sidebarMachineBadge, conn.Name.ToUpperInvariant());
            LinuxNative.tl_gtk_widget_add_css_class(sidebarMachineBadge, $"tl-machine-accent-{connIdx % WorkspaceTheme.MachineAccents.Length}");
        }
        else
        {
            LinuxNative.tl_gtk_label_set_text(sidebarMachineBadge, "LOCAL");
        }

        // 2. Render Machine-Scoped Spaces, Non-Archived Projects, and Loose Sessions
        LinuxNative.tl_gtk_box_clear(sidebarTreeBox);
        var scopeConnId = state.ActiveConnectionId;

        var scopedSpaces = state.Spaces.Where(s => s.ConnectionId == scopeConnId).ToArray();
        var scopedSpaceIds = scopedSpaces.Select(s => s.Id).ToHashSet();
        var scopedProjects = state.Projects
            .Where(p => !p.IsArchived && p.Location.ConnectionId == scopeConnId)
            .ToArray();
        var scopedLooseSessions = state.Sessions
            .Where(s => s.ProjectId is null && s.Location.ConnectionId == scopeConnId)
            .ToArray();

        if (scopedSpaces.Length == 0 && scopedProjects.Length == 0 && scopedLooseSessions.Length == 0)
        {
            var emptyLbl = GtkUi.Label("Aucun projet", cssClass: "tl-muted tl-small");
            LinuxNative.tl_gtk_widget_set_margins(emptyLbl, 10, 6, 8, 8);
            LinuxNative.tl_gtk_box_append(sidebarTreeBox, emptyLbl);
            return;
        }

        // Render Spaces & their nested projects + space-scoped loose sessions
        foreach (var space in scopedSpaces)
        {
            LinuxNative.tl_gtk_box_append(sidebarTreeBox, BuildSpaceRowWidget(space));
            if (!space.Collapsed)
            {
                var spaceProjects = scopedProjects.Where(p => p.SpaceId == space.Id).ToArray();
                foreach (var proj in spaceProjects)
                    AppendProjectSubtree(proj, indentPx: 10);

                var spaceSessions = scopedLooseSessions.Where(s => s.SpaceId == space.Id).ToArray();
                foreach (var sess in spaceSessions)
                    LinuxNative.tl_gtk_box_append(sidebarTreeBox, BuildSessionRowWidget(sess, indentPx: 14));
            }
        }

        // Render Root Projects (not inside a space on this machine)
        var rootProjects = scopedProjects.Where(p => p.SpaceId is null || !scopedSpaceIds.Contains(p.SpaceId.Value)).ToArray();
        foreach (var proj in rootProjects)
            AppendProjectSubtree(proj, indentPx: 0);

        // Render Root Loose Sessions
        var rootSessions = scopedLooseSessions.Where(s => s.SpaceId is null || !scopedSpaceIds.Contains(s.SpaceId.Value)).ToArray();
        if (rootSessions.Length > 0)
        {
            if (scopedSpaces.Length > 0 || rootProjects.Length > 0)
                LinuxNative.tl_gtk_box_append(sidebarTreeBox, GtkUi.Label("TERMINALS", cssClass: "tl-section-title"));

            foreach (var sess in rootSessions)
                LinuxNative.tl_gtk_box_append(sidebarTreeBox, BuildSessionRowWidget(sess, indentPx: 2));
        }
    }

    private void AppendProjectSubtree(ProjectState project, int indentPx)
    {
        LinuxNative.tl_gtk_box_append(sidebarTreeBox, BuildProjectRowWidget(project, indentPx));
        if (!project.Collapsed)
        {
            var projSessions = state.Sessions.Where(s => s.ProjectId == project.Id).ToArray();
            foreach (var sess in projSessions)
                LinuxNative.tl_gtk_box_append(sidebarTreeBox, BuildSessionRowWidget(sess, indentPx + 14));
        }
    }

    private nint BuildSpaceRowWidget(SpaceState space)
    {
        var isSel = selectedItemKind == "space" && selectedItemId == space.Id;
        var row = GtkUi.Box(vertical: false, spacing: 4, cssClass: isSel ? "tl-sidebar-row tl-sidebar-row-selected" : "tl-sidebar-row");

        var arrow = space.Collapsed ? "▸" : "▾";
        var toggleBtn = GtkUi.Button(
            $"{arrow} {space.Name.ToUpperInvariant()}",
            () =>
            {
                space.Collapsed = !space.Collapsed;
                selectedItemKind = "space";
                selectedItemId = space.Id;
                MarkWorkspaceDirty();
                RebuildSidebarHeaderAndTree();
            },
            cssClass: "tl-btn-flat tl-section-title");
        LinuxNative.tl_gtk_widget_set_expand(toggleBtn, 1, 0);
        LinuxNative.tl_gtk_box_append(row, toggleBtn);

        var addProjBtn = GtkUi.Button("+", () => _ = PromptCreateProjectAsync(space.Id), "New Project in Space", "tl-btn-flat tl-small");
        nint menuBtn = 0;
        menuBtn = GtkUi.Button("⋯", () => ShowSpaceContextMenu(menuBtn, space), "Space Actions", "tl-btn-flat tl-small");
        LinuxNative.tl_gtk_box_append(row, addProjBtn);
        LinuxNative.tl_gtk_box_append(row, menuBtn);

        GtkUi.AttachRightClick(row, (x, y) => ShowSpaceContextMenu(row, space, x, y));
        return row;
    }

    private nint BuildProjectRowWidget(ProjectState project, int indentPx)
    {
        var isSel = selectedItemKind == "project" && selectedItemId == project.Id;
        var row = GtkUi.Box(vertical: false, spacing: 2, cssClass: isSel ? "tl-sidebar-row tl-sidebar-row-selected" : "tl-sidebar-row");
        if (indentPx > 0)
            LinuxNative.tl_gtk_widget_set_margins(row, 0, 0, indentPx, 0);

        var arrow = project.Collapsed ? "▸" : "▾";
        var discloseBtn = GtkUi.Button(arrow, () =>
        {
            project.Collapsed = !project.Collapsed;
            MarkWorkspaceDirty();
            RebuildSidebarHeaderAndTree();
        }, cssClass: "tl-btn-flat tl-small tl-muted");
        LinuxNative.tl_gtk_box_append(row, discloseBtn);

        var nameBtn = GtkUi.Button(
            project.Name,
            () => SelectProjectOrFirstSession(project),
            tooltip: project.Location.Directory,
            cssClass: "tl-btn-flat tl-bold");
        LinuxNative.tl_gtk_widget_set_expand(nameBtn, 1, 0);
        LinuxNative.tl_gtk_box_append(row, nameBtn);

        // ⑂ Worktree session button, + New session button, ⋯ Project menu button
        var wtBtn = GtkUi.Button("⑂", () => _ = CreateAndSelectSessionInteractiveAsync(project.Id, project.SpaceId, isolated: true),
            "New Isolated Git Worktree Session", "tl-btn-flat tl-small");
        var plusBtn = GtkUi.Button("+", () => _ = CreateAndSelectSessionInteractiveAsync(project.Id, project.SpaceId, isolated: false),
            "New Terminal Session", "tl-btn-flat tl-small");
        nint menuBtn = 0;
        menuBtn = GtkUi.Button("⋯", () => ShowProjectContextMenu(menuBtn, project), "Project Actions", "tl-btn-flat tl-small");

        LinuxNative.tl_gtk_box_append(row, wtBtn);
        LinuxNative.tl_gtk_box_append(row, plusBtn);
        LinuxNative.tl_gtk_box_append(row, menuBtn);

        GtkUi.AttachRightClick(row, (x, y) => ShowProjectContextMenu(row, project, x, y));
        return row;
    }

    private nint BuildSessionRowWidget(SessionState session, int indentPx)
    {
        var isSel = activeView == WorkspaceViewKind.Projects && state.SelectedSession == session.Id;
        var row = GtkUi.Box(vertical: false, spacing: 4, cssClass: isSel ? "tl-sidebar-row tl-sidebar-row-selected" : "tl-sidebar-row");
        if (indentPx > 0)
            LinuxNative.tl_gtk_widget_set_margins(row, 0, 0, indentPx, 0);

        var prefix = session.Worktree is not null ? "⑂ " : "❯_ ";
        var displayTitle = !string.IsNullOrWhiteSpace(session.Conversation)
            ? session.Conversation
            : session.Name;
        if (displayTitle.Length > 26)
            displayTitle = displayTitle[..24] + "…";

        var selectBtn = GtkUi.Button(
            prefix + displayTitle,
            () => SelectSession(session.Id, focus: true),
            tooltip: session.Worktree is { } wt
                ? $"{session.Name} · {wt.Branch}\n{session.Location.Directory}"
                : $"{session.Name}\n{session.Location.Directory}",
            cssClass: isSel ? "tl-btn-flat tl-bold" : "tl-btn-flat");
        LinuxNative.tl_gtk_widget_set_expand(selectBtn, 1, 0);
        LinuxNative.tl_gtk_box_append(row, selectBtn);

        if (session.AgentApplications.Count > 0)
        {
            var pal = CurrentThemePalette();
            var iconPic = GtkUi.PictureFromSvg(AgentVectorIcons.SvgFor(session.AgentApplications[0], pal.Accent, 13), 13, 13);
            LinuxNative.tl_gtk_box_append(row, iconPic);
        }

        nint menuBtn = 0;
        menuBtn = GtkUi.Button("⋯", () => ShowSessionContextMenu(menuBtn, session), "Session Actions", "tl-btn-flat tl-small");
        LinuxNative.tl_gtk_box_append(row, menuBtn);

        GtkUi.AttachRightClick(row, (x, y) => ShowSessionContextMenu(row, session, x, y));
        return row;
    }

    // =========================================================================
    // SIDEBAR CONTEXT MENUS (Space / Project / Session)
    // =========================================================================

    private void ShowSpaceContextMenu(nint anchor, SpaceState space, double x = -1, double y = -1)
    {
        var scopedSpaces = state.Spaces.Where(s => s.ConnectionId == space.ConnectionId).ToList();
        var idx = scopedSpaces.FindIndex(s => s.Id == space.Id);

        var items = new List<(string Label, Action? Handler, bool Enabled)>
        {
            ("New Project in Space…", () => _ = PromptCreateProjectAsync(space.Id), true),
            ("Attach Existing Folder…", () => _ = PromptAttachFolderAsync(space.Id), true),
            ("New Terminal in Space", () => _ = CreateAndSelectSessionInteractiveAsync(null, space.Id, false), true),
            ("---", null, false),
            ("Rename Space…", () => _ = PromptRenameInteractiveAsync("space", space.Id, space.Name), true),
            ("Move Up", () => MoveItem("space", space.Id, "root", null, Math.Max(0, idx - 1)), idx > 0),
            ("Move Down", () => MoveItem("space", space.Id, "root", null, idx + 1), idx >= 0 && idx + 1 < scopedSpaces.Count),
            ("---", null, false),
            ("Remove Space (Keep Projects)", () => _ = RemoveItemAsync("space", space.Id), true)
        };
        GtkUi.ShowMenu(anchor, items, x, y);
    }

    private void ShowProjectContextMenu(nint anchor, ProjectState project, double x = -1, double y = -1)
    {
        var isLocal = project.Location.Kind == HostKind.Local;
        var isSsh = project.Location.Kind == HostKind.Ssh;
        var siblingProjects = state.Projects
            .Where(p => !p.IsArchived && p.Location.ConnectionId == project.Location.ConnectionId && p.SpaceId == project.SpaceId)
            .ToList();
        var idx = siblingProjects.FindIndex(p => p.Id == project.Id);

        var items = new List<(string Label, Action? Handler, bool Enabled)>
        {
            ("New Terminal Session", () => _ = CreateAndSelectSessionInteractiveAsync(project.Id, project.SpaceId, false), true),
            ("New Isolated Worktree Session (⑂)", () => _ = CreateAndSelectSessionInteractiveAsync(project.Id, project.SpaceId, true), true),
            ("---", null, false),
            ("Rename…", () => _ = PromptRenameInteractiveAsync("project", project.Id, project.Name), true),
            ("Open in File Manager", () => GtkUi.OpenInFileManager(project.Location.Directory), isLocal)
        };

        if (isSsh)
            items.Add(("Refresh Remote Sessions", () => _ = RefreshRemoteSessionsAsync(project), true));

        items.Add(("---", null, false));
        var machineSpaces = state.Spaces.Where(s => s.ConnectionId == project.Location.ConnectionId).ToArray();
        if (project.SpaceId is not null)
            items.Add(("Move to Root (Outside Space)", () => MoveItem("project", project.Id, "root", null, null), true));

        foreach (var sp in machineSpaces)
        {
            var capturedSpace = sp;
            if (project.SpaceId != sp.Id)
                items.Add(($"Move to Space: {sp.Name}", () => MoveItem("project", project.Id, "space", capturedSpace.Id, null), true));
        }

        items.Add(("Move Up", () => MoveItem("project", project.Id, project.SpaceId.HasValue ? "space" : "root", project.SpaceId, Math.Max(0, idx - 1)), idx > 0));
        items.Add(("Move Down", () => MoveItem("project", project.Id, project.SpaceId.HasValue ? "space" : "root", project.SpaceId, idx + 1), idx >= 0 && idx + 1 < siblingProjects.Count));
        items.Add(("---", null, false));
        items.Add(("Archive Project", () => SetArchiveProject(project, archived: true), true));
        items.Add(("Remove Project…", () => _ = RemoveProjectInteractiveAsync(project), true));

        GtkUi.ShowMenu(anchor, items, x, y);
    }

    private void ShowSessionContextMenu(nint anchor, SessionState session, double x = -1, double y = -1)
    {
        var isLocal = session.Location.Kind == HostKind.Local;
        var items = new List<(string Label, Action? Handler, bool Enabled)>
        {
            ("Open Terminal Tab", () =>
            {
                SelectSession(session.Id, focus: true);
                EnsureSessionDock(session).OpenTerminalTab();
            }, true),
            ("Open Chatable Tab", () =>
            {
                SelectSession(session.Id, focus: true);
                EnsureSessionDock(session).OpenChatableTab();
            }, true),
            ("Open File Explorer", () =>
            {
                SelectSession(session.Id, focus: true);
                EnsureSessionDock(session).OpenExplorerTab();
            }, true),
            ("Open Git Diff", () =>
            {
                SelectSession(session.Id, focus: true);
                EnsureSessionDock(session).OpenGitDiffTab();
            }, true),
            ("---", null, false),
            ("Rename Session…", () => _ = PromptRenameInteractiveAsync("session", session.Id, session.Name), true),
            ("Open in File Manager", () =>
            {
                var dir = sessionDocks.TryGetValue(session.Id, out var d) ? d.FocusedWorkingDirectory() : session.Location.Directory;
                GtkUi.OpenInFileManager(dir);
            }, isLocal)
        };

        var machineProjects = state.Projects
            .Where(p => !p.IsArchived && p.Location.ConnectionId == session.Location.ConnectionId)
            .ToArray();
        if (session.ProjectId is not null || machineProjects.Length > 0)
        {
            items.Add(("---", null, false));
            if (session.ProjectId is not null)
                items.Add(("Move to Loose Terminals (Root)", () => MoveItem("session", session.Id, "root", null, null), true));
            foreach (var p in machineProjects.Take(8))
            {
                var capturedProj = p;
                if (session.ProjectId != p.Id)
                    items.Add(($"Move to Project: {p.Name}", () => MoveItem("session", session.Id, "project", capturedProj.Id, null), true));
            }
        }

        items.Add(("---", null, false));
        items.Add(("Close Session…", () => _ = RemoveSessionInteractiveAsync(session), true));
        GtkUi.ShowMenu(anchor, items, x, y);
    }

    // =========================================================================
    // PERSISTENT BOTTOM RUNNING AGENTS PANEL (SidebarAgentsPanel)
    // =========================================================================

    public void RefreshRunningAgentsPanel(bool forceRebuild = false)
    {
        if (disposed || agentsListBox == 0)
            return;

        var livePaneMap = new Dictionary<Guid, LivePaneAgentInfo>();
        var liveChatMap = new Dictionary<Guid, LiveChatableAgentInfo>();
        foreach (var dock in sessionDocks.Values)
            dock.CollectLiveAgents(livePaneMap, liveChatMap);

        var allEntries = SidebarAgentsAggregator.BuildEntries(
            state,
            livePaneMap,
            liveChatMap,
            ctoWorkers: BuildCtoWorkerAgentEntries());
        currentAgentShortcutEntries = SidebarAgentsAggregator.OrderedForShortcuts(
            allEntries,
            sortByRecentActivity: state.Preferences.SidebarAgentsSortRecent,
            collapsedGroups: collapsedAgentGroups);

        var now = DateTimeOffset.UtcNow;
        var sigBuilder = new System.Text.StringBuilder(256);
        sigBuilder.Append(state.Preferences.SidebarAgentsSortRecent ? 'R' : 'G');
        sigBuilder.Append('|').Append(string.Join(',', collapsedAgentGroups));
        foreach (var e in allEntries)
        {
            sigBuilder.Append('|')
                .Append(e.Key).Append(':')
                .Append(e.Agent).Append(':')
                .Append(e.State).Append(':')
                .Append(e.ProjectName).Append(':')
                .Append(e.ConversationTitle).Append(':')
                .Append(SidebarAgentsAggregator.FormatElapsed(e.ActivitySince, now));
        }

        var nextSig = sigBuilder.ToString();
        if (!forceRebuild && string.Equals(nextSig, lastAgentsRenderSignature, StringComparison.Ordinal))
            return;
        lastAgentsRenderSignature = nextSig;

        LinuxNative.tl_gtk_label_set_text(agentsCountBadge, allEntries.Count.ToString());
        LinuxNative.tl_gtk_box_clear(agentsListBox);

        if (allEntries.Count == 0)
        {
            // Collapse Running Agents Panel to compact 34px header strip when 0 agents are active
            LinuxNative.tl_gtk_widget_set_visible(agentsListScroll, 0);
            LinuxNative.tl_gtk_widget_set_size_request(agentsPanelRoot, -1, 34);
            AdjustAgentsPanedHeight(collapsed: true);
            return;
        }

        // Expand Running Agents Panel to saved SidebarAgentsHeight (default 200px)
        LinuxNative.tl_gtk_widget_set_visible(agentsListScroll, 1);
        var desiredHeight = (int)Math.Clamp(state.Preferences.SidebarAgentsHeight, 100.0, 500.0);
        LinuxNative.tl_gtk_widget_set_size_request(agentsPanelRoot, -1, Math.Min(desiredHeight, 140));
        AdjustAgentsPanedHeight(collapsed: false, desiredHeight);

        var shortcutLookup = new Dictionary<string, int>(StringComparer.Ordinal);
        for (var i = 0; i < currentAgentShortcutEntries.Count; i++)
            shortcutLookup[currentAgentShortcutEntries[i].Key] = i + 1;

        if (state.Preferences.SidebarAgentsSortRecent)
        {
            foreach (var entry in SidebarAgentsAggregator.SortByRecentActivity(allEntries))
                LinuxNative.tl_gtk_box_append(agentsListBox, BuildAgentRowWidget(entry, now, shortcutLookup.GetValueOrDefault(entry.Key)));
        }
        else
        {
            var sections = SidebarAgentsAggregator.GroupByState(allEntries);
            foreach (var section in sections)
            {
                var capturedGroup = section.Group;
                var isGroupCollapsed = collapsedAgentGroups.Contains(capturedGroup);
                var arrow = isGroupCollapsed ? "▸" : "▾";

                var grpBtn = GtkUi.Button(
                    $"{arrow} {section.Title.ToUpperInvariant()} ({section.Entries.Count})",
                    () =>
                    {
                        if (!collapsedAgentGroups.Remove(capturedGroup))
                            collapsedAgentGroups.Add(capturedGroup);
                        RefreshRunningAgentsPanel(forceRebuild: true);
                    },
                    cssClass: "tl-btn-flat tl-section-title");
                LinuxNative.tl_gtk_box_append(agentsListBox, grpBtn);

                if (!isGroupCollapsed)
                {
                    foreach (var entry in section.Entries)
                        LinuxNative.tl_gtk_box_append(agentsListBox, BuildAgentRowWidget(entry, now, shortcutLookup.GetValueOrDefault(entry.Key)));
                }
            }
        }
    }

    private void AdjustAgentsPanedHeight(bool collapsed, int expandedHeight = 200)
    {
        var totalH = LinuxNative.tl_gtk_widget_get_height(sidebarVerticalPaned);
        if (totalH <= 80) return;

        suppressAgentsPanedCallback = true;
        try
        {
            var targetPos = collapsed
                ? Math.Max(40, totalH - 36)
                : Math.Max(80, totalH - expandedHeight);
            LinuxNative.tl_gtk_paned_set_position(sidebarVerticalPaned, targetPos);
        }
        finally
        {
            suppressAgentsPanedCallback = false;
        }
    }

    private nint BuildAgentRowWidget(LiveAgentEntry entry, DateTimeOffset now, int shortcutIndex)
    {
        var pal = CurrentThemePalette();
        var isWaiting = entry.State.IsWaiting();
        var iconColor = isWaiting
            ? pal.Attention
            : entry.State == AgentProgramState.Working
                ? pal.Accent
                : pal.Muted;

        var statusGlyph = entry.State switch
        {
            AgentProgramState.Approval => "⚠",
            AgentProgramState.Blocked => "?",
            AgentProgramState.Error => "!",
            AgentProgramState.Done => "✓",
            AgentProgramState.Working => "●",
            _ => "○"
        };

        var elapsed = SidebarAgentsAggregator.FormatElapsed(entry.ActivitySince, now);
        var summaryText = $"{entry.ProjectName} · {entry.ConversationTitle}";
        if (summaryText.Length > 28)
            summaryText = summaryText[..26] + "…";

        var rowBox = GtkUi.Box(vertical: false, spacing: 6);
        var svgPic = GtkUi.PictureFromSvg(AgentVectorIcons.SvgFor(entry.Agent.ToSlug(), iconColor, 14), 14, 14);
        LinuxNative.tl_gtk_box_append(rowBox, svgPic);

        var titleLbl = GtkUi.Label(summaryText, cssClass: isWaiting ? "tl-small tl-bold" : "tl-small", ellipsize: true);
        LinuxNative.tl_gtk_widget_set_expand(titleLbl, 1, 0);
        LinuxNative.tl_gtk_box_append(rowBox, titleLbl);

        var rightMeta = shortcutIndex > 0 ? $"{statusGlyph} {elapsed} ^{shortcutIndex}" : $"{statusGlyph} {elapsed}";
        var metaCss = isWaiting ? "tl-mono tl-small tl-attention" : "tl-mono tl-small tl-muted";
        LinuxNative.tl_gtk_box_append(rowBox, GtkUi.Label(rightMeta, cssClass: metaCss));

        var captured = entry;
        var tooltip = $"{entry.Agent.ToDisplayName()} · {entry.State.ToStatusLabel()}\n{entry.ProjectName} · {entry.ConversationTitle}"
                      + (shortcutIndex > 0 ? $"\nShortcut: Ctrl+{shortcutIndex}" : "");

        return GtkUi.IconButton(
            rowBox,
            () => JumpToLiveAgent(captured),
            tooltip: tooltip,
            cssClass: isWaiting ? "tl-sidebar-row tl-attention" : "tl-sidebar-row");
    }

    public bool JumpToAgentShortcut(int shortcutNumber)
    {
        var target = SidebarAgentsAggregator.GetShortcutTarget(currentAgentShortcutEntries, shortcutNumber);
        if (target is null)
            return false;
        JumpToLiveAgent(target);
        return true;
    }

    public void JumpToLiveAgent(LiveAgentEntry entry)
    {
        if (entry.IsCtoWorker && entry.CtoWorkerId is Guid workerId)
        {
            SwitchView(WorkspaceViewKind.Cto);
            EnsureCtoView().InspectWorker(workerId);
            return;
        }

        if (state.ActiveConnectionId != entry.ConnectionId)
            state.ActiveConnectionId = entry.ConnectionId;

        activeView = WorkspaceViewKind.Projects;
        if (entry.PaneId is { } paneId)
        {
            SelectPaneGlobal(paneId, focus: true);
        }
        else if (entry.ChatableTabId is { } chatId)
        {
            SelectSession(entry.SessionId, focus: false);
            SelectDockTabGlobal(chatId, focus: true);
        }
        else
        {
            SelectSession(entry.SessionId, focus: true);
        }
    }
}
