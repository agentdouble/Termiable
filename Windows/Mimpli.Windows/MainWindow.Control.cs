using System.IO;
using System.Text;
using System.Text.Json;
using System.Windows.Threading;
using Termiable.Core.Agents;
using Termiable.Core.Chatable;
using Termiable.Core.Control;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

internal sealed partial class MainWindow
{
    private ControlServer? control;
    private SkillInstaller? skillInstaller;
    private bool controlBusy;

    private void StartControl()
    {
        try
        {
            control = new ControlServer(
                store.DirectoryPath,
                (request, cancellation) =>
                    Dispatcher.InvokeAsync(() => HandleControl(request, cancellation), DispatcherPriority.Background, cancellation).Task.Unwrap());

            if (store.IsPrimary)
            {
                skillInstaller = new SkillInstaller(control);
                _ = skillInstaller.EnrollAsync(ExecutionLocation.Home);
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            Report(error.Message);
        }
    }

    private async Task<ControlResponse> HandleControl(ControlRequest request, CancellationToken cancellation)
    {
        if (closing)
            return ControlResponse.Failure($"{AppChannel.Title} is closing.");

        if (request.PaneId is Guid owner)
        {
            try
            {
                return ControlResponse.Success(await BrowserControl(owner, request, cancellation));
            }
            catch (Exception error)
            {
                return ControlResponse.Failure(error.GetBaseException().Message);
            }
        }

        try
        {
            ToolSchemas.Validate(ToolSchemas.Control, request.Tool, request.Arguments);

            if (request.Tool == "mimpli_state")
                return ControlResponse.Success(ControlSnapshot());

            if (request.Tool is "mimpli_cto_worker_list" or "mimpli_cto_worker_read"
                or "mimpli_cto_state" or "mimpli_cto_project_list" or "mimpli_cto_project_search"
                or "mimpli_cto_memory_read"
                or "mimpli_cto_kanban_status" or "mimpli_cto_kanban_list" or "mimpli_cto_kanban_read")
                return ControlResponse.Success(await ControlCtoActionAsync(request.Tool, request.Arguments, cancellation));

            if (request.Tool == "mimpli_terminal_read")
            {
                var paneId = Id(request.Arguments, "pane_id")!.Value;
                FindPane(paneId);
                var terminal = panes.GetValueOrDefault(paneId);
                var max = Number(request.Arguments, "lines", 100);
                return ControlResponse.Success(new
                {
                    pane_id = paneId,
                    running = terminal?.Running == true,
                    text = terminal?.Text(max) ?? ""
                });
            }

            if (controlBusy || !IsEnabled)
                return ControlResponse.Failure($"{AppChannel.Title} is busy. Read its state before retrying.");

            controlBusy = true;
            try
            {
                var result = await ControlAction(request.Tool, request.Arguments, cancellation);
                if (!closing && request.Tool != "mimpli_terminal_send")
                    store.Save(state);
                return ControlResponse.Success(result);
            }
            finally
            {
                controlBusy = false;
            }
        }
        catch (Exception error)
        {
            return ControlResponse.Failure(error.GetBaseException().Message);
        }
    }

    private async Task<object> ControlAction(string tool, JsonElement args, CancellationToken cancellation)
    {
        var kind = String(args, "kind");
        var id = Id(args, "id") ?? Guid.Empty;
        var name = String(args, "name");

        switch (tool)
        {
            case "mimpli_space_create":
            {
                var distro = String(args, "distribution");
                var connId = Id(args, "connection_id");
                if (distro is not null && connId.HasValue)
                    throw new InvalidOperationException("Choose either distribution or connection_id, not both.");
                if (connId is Guid sshId && state.Connections.All(c => c.Id != sshId))
                    throw new InvalidOperationException("Unknown SSH connection.");

                var effectiveConn = connId ?? (distro is null ? state.ActiveConnectionId : null);
                var effectiveDist = effectiveConn.HasValue ? null : (distro ?? state.ActiveDistribution);

                var space = new SpaceState
                {
                    Name = CheckedName(name),
                    ConnectionId = effectiveConn,
                    Distribution = effectiveDist
                };
                state.Spaces.Add(space);
                RenderSidebar();
                return new
                {
                    id = space.Id,
                    name = space.Name,
                    connection_id = space.ConnectionId,
                    distribution = space.Distribution
                };
            }

            case "mimpli_project_create":
            case "mimpli_project_attach":
                return await ControlProject(args, create: tool == "mimpli_project_create", cancellation);

            case "mimpli_session_create":
            {
                var projectId = Id(args, "project_id");
                var parentSpace = Id(args, "space_id");
                var parentProject = projectId is Guid projectKey ? FindProject(projectKey) : null;
                if (parentSpace is Guid spaceKey)
                    FindSpace(spaceKey);

                var target = parentProject?.Location ?? ControlTarget(args, create: false);
                IsolatedWorktree? isolated = null;
                var sessionId = Guid.NewGuid();
                if (Flag(args, "isolated"))
                {
                    if (parentProject is null)
                        throw new InvalidOperationException("Choose a project for a worktree.");
                    var created = await WorktreeService.Create(parentProject, sessionId);
                    target = created.Location;
                    isolated = created.Worktree;
                }

                var createdSession = AddSession(
                    target,
                    parentProject,
                    parentSpace,
                    isolated,
                    sessionId,
                    name is null ? null : CheckedName(name));

                return new
                {
                    id = createdSession.Id,
                    session_id = createdSession.Id,
                    pane_id = createdSession.ActiveTab.ActivePane.Id,
                    tab_id = createdSession.ActiveTab.Id,
                    path = createdSession.Location.Directory,
                    worktree = createdSession.Worktree
                };
            }

            case "mimpli_rename":
            {
                var label = CheckedName(name);
                switch (kind)
                {
                    case "space":
                        FindSpace(id).Name = label;
                        break;
                    case "project":
                        FindProject(id).Name = label;
                        break;
                    default:
                        FindSession(id).Name = label;
                        break;
                }
                RenderSidebar();
                RenderAgentsPanel();
                if (active is not null && activeView == WorkspaceViewKind.Projects)
                    RenderSession();
                return new { id, name = label };
            }

            case "mimpli_select":
                ControlSelect(kind!, id);
                return ControlSnapshot();

            case "mimpli_disclosure":
            {
                var expanded = Flag(args, "expanded");
                switch (kind)
                {
                    case "machine":
                        if (id != Guid.Empty && state.Connections.All(c => c.Id != id))
                            throw Missing("machine");
                        if (expanded)
                            state.Preferences.CollapsedMachineIds.Remove(id);
                        else if (!state.Preferences.CollapsedMachineIds.Contains(id))
                            state.Preferences.CollapsedMachineIds.Add(id);

                        if (!expanded)
                        {
                            Guid? targetConn = id == Guid.Empty ? null : id;
                            foreach (var space in state.Spaces.Where(s => s.ConnectionId == targetConn))
                                space.Collapsed = true;
                            foreach (var project in state.Projects.Where(p => p.Location.ConnectionId == targetConn))
                                project.Collapsed = true;
                        }
                        break;

                    case "space":
                        FindSpace(id).Collapsed = !expanded;
                        if (!expanded)
                        {
                            foreach (var project in state.Projects.Where(p => p.SpaceId == id))
                                project.Collapsed = true;
                        }
                        break;

                    default:
                        FindProject(id).Collapsed = !expanded;
                        break;
                }
                RenderSidebar();
                return new { id, expanded };
            }

            case "mimpli_move":
                ControlMove(kind!, id, String(args, "destination_kind")!, Id(args, "destination_id"), Number(args, "index", -1));
                return new { id, moved = true };

            case "mimpli_view":
            {
                var view = String(args, "view")!;
                var targetView = view switch
                {
                    "cto" => WorkspaceViewKind.Cto,
                    "settings" => WorkspaceViewKind.Settings,
                    _ => WorkspaceViewKind.Projects
                };
                if (targetView is WorkspaceViewKind.Projects or WorkspaceViewKind.Cto && state.Preferences.HideSidebar)
                    ToggleSidebar();
                SwitchView(targetView);
                return new { view };
            }

            case "mimpli_terminal_send":
            {
                var paneId = Id(args, "pane_id")!.Value;
                var text = String(args, "text")! + (Flag(args, "submit") ? "\r" : "");
                if (panes.GetValueOrDefault(paneId)?.TrySend(text) != true)
                    throw new InvalidOperationException("The terminal is closed or its input queue is full.");
                return new { pane_id = paneId, sent_bytes = Encoding.UTF8.GetByteCount(text) };
            }

            case "mimpli_terminal_split":
            {
                var (session, tab, pane) = FindPane(Id(args, "pane_id")!.Value);
                Split(String(args, "direction") == "down", session, tab, pane);
                Pane(session, tab, tab.ActivePane).Start();
                return new { session_id = session.Id, tab_id = tab.Id, pane_id = tab.ActivePane.Id };
            }

            case "mimpli_terminal_tab_create":
            {
                var targetSession = FindSession(Id(args, "session_id")!.Value);
                AddTerminalTab(targetSession, null);
                Pane(targetSession, targetSession.ActiveTab, targetSession.ActiveTab.ActivePane).Start();
                return new
                {
                    session_id = targetSession.Id,
                    tab_id = targetSession.ActiveTab.Id,
                    pane_id = targetSession.ActiveTab.ActivePane.Id
                };
            }

            case "mimpli_chatable_open":
                return ControlChatableOpen(args);

            case "mimpli_cto_state":
            case "mimpli_cto_send":
            case "mimpli_cto_stop":
            case "mimpli_cto_project_list":
            case "mimpli_cto_project_search":
            case "mimpli_cto_project_create":
            case "mimpli_cto_project_add":
            case "mimpli_cto_project_toggle":
            case "mimpli_cto_project_set_enabled":
            case "mimpli_cto_project_archive":
            case "mimpli_cto_project_remove":
            case "mimpli_cto_worker_spawn":
            case "mimpli_cto_worker_send":
            case "mimpli_cto_worker_stop":
            case "mimpli_cto_worker_remove":
            case "mimpli_cto_memory_update":
            case "mimpli_cto_kanban_create":
            case "mimpli_cto_kanban_update":
            case "mimpli_cto_peekaboo":
                return await ControlCtoActionAsync(tool, args, cancellation);

            case "mimpli_tab_move":
            {
                var tabId = Id(args, "tab_id")!.Value;
                var destinationTab = Id(args, "target_tab_id")!.Value;
                var source = FindTab(tabId);
                var destination = FindTab(destinationTab);
                if (source != destination)
                    throw new InvalidOperationException("Both tabs must belong to the same session.");
                var group = DockLayout.FindLeaf(DockLayout.Ensure(source), destinationTab)
                            ?? throw Missing("tab");
                var edge = Enum.Parse<DropEdge>(String(args, "position")!, ignoreCase: true);
                DockLayout.Move(source, tabId, group, edge, null);
                RedrawSession(source);
                return new { session_id = source.Id, tab_id = tabId };
            }

            case "mimpli_remove":
                await ControlRemove(kind!, id);
                return new { id, removed = true };

            default:
                throw new InvalidOperationException($"Unknown tool: {tool}.");
        }
    }

    // -------------------------------------------------------------------------
    // Chatable Open Control Tool (mimpli_chatable_open)
    // -------------------------------------------------------------------------

    private object ControlChatableOpen(JsonElement args)
    {
        if (string.Equals(String(args, "mode"), "cto", StringComparison.OrdinalIgnoreCase))
        {
            SwitchView(WorkspaceViewKind.Cto);
            return new
            {
                id = state.Cto.TabId,
                tab_id = state.Cto.TabId,
                mode = "cto",
                agent = state.Cto.AgentKind.ToWireName()
            };
        }

        SessionState targetSession;
        Guid? besideTabId = null;
        string? paneLiveDir = null;

        if (Id(args, "pane_id") is Guid paneId)
        {
            var (paneSession, paneTab, paneState) = FindPane(paneId);
            targetSession = paneSession;
            besideTabId = paneTab.Id;
            paneLiveDir = panes.GetValueOrDefault(paneState.Id)?.TryGetLiveDirectory() ?? paneState.Directory;
        }
        else if (Id(args, "session_id") is Guid sessionId)
        {
            targetSession = FindSession(sessionId);
        }
        else if (active is not null)
        {
            targetSession = active;
        }
        else
        {
            targetSession = AddSession(ExecutionLocation.Home);
        }

        var dir = String(args, "directory") ?? paneLiveDir ?? targetSession.Location.Directory;
        var agent = String(args, "agent");
        var prompt = String(args, "prompt");
        var split = Flag(args, "split");

        SwitchView(WorkspaceViewKind.Projects);
        if (active != targetSession)
            SelectSession(targetSession);

        var chatTab = OpenChatable(
            session: targetSession,
            group: null,
            agent: agent,
            directory: dir,
            initialPrompt: prompt,
            splitBesideFocused: split,
            besideTabId: besideTabId);

        return new
        {
            id = chatTab.Id,
            tab_id = chatTab.Id,
            session_id = targetSession.Id,
            agent = chatTab.GetAgentKind().ToWireName(),
            directory = chatTab.Directory
        };
    }

    // -------------------------------------------------------------------------
    // Project / Move / Select / Remove / Snapshot
    // -------------------------------------------------------------------------

    private async Task<object> ControlProject(JsonElement args, bool create, CancellationToken cancellation)
    {
        var target = ControlTarget(args, create);
        var spaceId = Id(args, "space_id");
        if (spaceId is Guid id)
            FindSpace(id);
        if (!create)
            target = target with { Directory = String(args, "path")! };

        cancellation.ThrowIfCancellationRequested();
        target = create
            ? await ProjectDirectories.Create(target, CheckedName(String(args, "name")), state.Connections)
            : await ProjectDirectories.Validate(target, state.Connections);

        var comparison = target.UsesWindowsPaths ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        var project = state.Projects.FirstOrDefault(value =>
            value.Location.Kind == target.Kind &&
            value.Location.Directory.Equals(target.Directory, comparison) &&
            value.Location.ConnectionId == target.ConnectionId &&
            string.Equals(value.Location.Distribution, target.Distribution, StringComparison.OrdinalIgnoreCase));

        if (project is null)
        {
            project = new ProjectState
            {
                Name = target.Name.Length > 0 ? target.Name : target.Directory,
                Location = target,
                SpaceId = spaceId
            };
            state.Projects.Add(project);
        }
        else
        {
            if (project.IsArchived)
                project.ArchivedAt = null;
            if (spaceId.HasValue)
                project.SpaceId = spaceId;
        }

        state.ActiveConnectionId = project.Location.ConnectionId;
        state.ActiveDistribution = project.Location.Kind == HostKind.Wsl ? project.Location.Distribution : null;
        RenderRail();
        RenderSidebar();
        archivedProjectsPanel?.Refresh();

        return new
        {
            id = project.Id,
            project_id = project.Id,
            name = project.Name,
            path = project.Location.Directory,
            distribution = project.Location.Distribution,
            connection_id = project.Location.ConnectionId,
            archived = project.IsArchived
        };
    }

    private ExecutionLocation ControlTarget(JsonElement args, bool create)
    {
        var distro = String(args, "distribution");
        var remote = Id(args, "connection_id");
        if (distro is not null && remote.HasValue)
            throw new InvalidOperationException("Choose one machine.");
        if (remote is Guid id)
        {
            var connection = state.Connections.FirstOrDefault(candidate => candidate.Id == id)
                             ?? throw new InvalidOperationException("Unknown SSH connection.");
            return new ExecutionLocation(HostKind.Ssh, create ? connection.ProjectsRoot : "~", ConnectionId: connection.Id);
        }
        if (distro is not null)
            return new ExecutionLocation(HostKind.Wsl, create ? "~/Projects" : "~", distro);

        return create
            ? ExecutionLocation.Home with { Directory = state.Preferences.ProjectsRoot }
            : ExecutionLocation.Home;
    }

    private void ControlMove(string kind, Guid id, string destination, Guid? target, int position)
    {
        if (destination != "root" && target is null || destination == "root" && target.HasValue)
            throw new InvalidOperationException("Choose an exact destination ID or the root.");

        Guid? machineConnId = null;
        if (destination == "machine")
        {
            var mId = target!.Value;
            if (mId != Guid.Empty && state.Connections.All(c => c.Id != mId))
                throw Missing("machine");
            machineConnId = mId == Guid.Empty ? null : mId;
        }

        var space = destination == "space" ? FindSpace(target!.Value) : null;
        var project = destination == "project" ? FindProject(target!.Value) : null;

        switch (kind)
        {
            case "space" when destination is "root" or "machine":
            {
                var movingSpace = FindSpace(id);
                if (destination == "machine")
                {
                    movingSpace.ConnectionId = machineConnId;
                    if (machineConnId.HasValue)
                        movingSpace.Distribution = null;
                }
                Reorder(state.Spaces, movingSpace, s => s.ConnectionId == movingSpace.ConnectionId && s.Distribution == movingSpace.Distribution, position);
                break;
            }

            case "project" when project is null:
            {
                var movedProject = FindProject(id);
                movedProject.SpaceId = space?.Id;
                Reorder(state.Projects, movedProject, item => item.SpaceId == movedProject.SpaceId, position);
                break;
            }

            case "session":
            {
                var session = FindSession(id);
                session.ProjectId = project?.Id;
                session.SpaceId = project?.SpaceId ?? space?.Id;
                Reorder(
                    state.Sessions,
                    session,
                    item => item.SpaceId == session.SpaceId && item.ProjectId == session.ProjectId,
                    position);
                break;
            }

            default:
                throw new InvalidOperationException("That item cannot be moved there.");
        }

        RenderSidebar();
    }

    private static void Reorder<T>(List<T> values, T item, Func<T, bool> peers, int index)
    {
        values.Remove(item);
        var group = values.Where(peers).ToArray();
        if (index >= 0 && index < group.Length)
            values.Insert(values.IndexOf(group[index]), item);
        else
            values.Add(item);
    }

    private void ControlSelect(string kind, Guid id)
    {
        switch (kind)
        {
            case "machine":
                if (id == Guid.Empty)
                {
                    SelectMachine(null, null);
                }
                else
                {
                    var conn = state.Connections.FirstOrDefault(c => c.Id == id) ?? throw Missing("machine");
                    SelectMachine(conn.Id, null);
                }
                break;

            case "pane":
                var (session, _, _) = FindPane(id);
                SelectSession(session, paneId: id);
                break;

            case "tab":
                var target = FindTab(id);
                SelectSession(target, dockTabId: id);
                break;

            case "session":
                SelectSession(FindSession(id));
                break;

            case "space":
                var space = FindSpace(id);
                space.Collapsed = false;
                SelectMachine(space.ConnectionId, space.Distribution);
                break;

            case "project":
                var project = FindProject(id);
                project.Collapsed = false;
                SelectMachine(project.Location.ConnectionId, project.Location.Kind == HostKind.Wsl ? project.Location.Distribution : null);
                break;
        }
    }

    private async Task ControlRemove(string kind, Guid id)
    {
        switch (kind)
        {
            case "space":
                RemoveSpace(FindSpace(id));
                return;

            case "project":
                if (await RemoveProject(FindProject(id), confirm: false))
                    return;
                break;

            case "session":
                if (await RemoveSession(FindSession(id), confirm: false))
                    return;
                break;

            case "pane":
                var (session, tab, pane) = FindPane(id);
                await ClosePane(session, tab, pane);
                if (!tab.Root.Panes().Contains(pane))
                    return;
                break;

            case "tab":
                var owner = FindTab(id);
                if (owner.Tabs.FirstOrDefault(item => item.Id == id) is { } terminal)
                {
                    await CloseTab(terminal, owner);
                    if (!owner.Tabs.Contains(terminal))
                        return;
                }
                else
                {
                    CloseDockTab(owner, id);
                    return;
                }
                break;
        }
        throw new InvalidOperationException("The item could not be removed. Check whether it is the last terminal or in use.");
    }

    private string ActiveViewWireName() => activeView switch
    {
        WorkspaceViewKind.Cto => "cto",
        WorkspaceViewKind.Settings => "settings",
        WorkspaceViewKind.ArchivedProjects => "archived_projects",
        _ => "projects"
    };

    private object ControlSnapshot()
    {
        object Describe(SessionState session)
        {
            var dock = DockLayout.Ensure(session);
            return new
            {
                id = session.Id,
                name = session.Name,
                title = session.Conversation ?? session.Name,
                project_id = session.ProjectId,
                space_id = session.SpaceId,
                connection_id = session.Location.ConnectionId,
                distribution = session.Location.Distribution,
                directory = session.Location.Directory,
                open = session.Tabs.SelectMany(static tab => tab.Root.Panes()).Any(pane => panes.GetValueOrDefault(pane.Id)?.Running == true),
                selected_tab_id = session.FocusedDockTab,
                tabs = session.Tabs.Select(tab => new
                {
                    id = tab.Id,
                    name = tab.Name,
                    selected_pane_id = tab.SelectedPane,
                    panes = tab.Root.Panes().Select(pane =>
                    {
                        var live = panes.GetValueOrDefault(pane.Id);
                        return new
                        {
                            id = pane.Id,
                            tab_id = tab.Id,
                            directory = live?.TryGetLiveDirectory() ?? pane.Directory ?? session.Location.Directory,
                            running = live?.Running == true,
                            focused = session.FocusedDockTab == tab.Id && tab.ActivePane.Id == pane.Id,
                            agent = live?.Agent is { Length: > 0 } ag ? ag : null,
                            state = live?.AgentKind is not null ? live.AgentState : null
                        };
                    })
                }),
                chrome_tabs = session.BrowserTabs.Select(static tab => new
                {
                    id = tab.Id,
                    title = tab.Title,
                    url = tab.Url,
                    owner_pane_id = tab.OwnerPaneId,
                    owner_id = tab.OwnerPaneId,
                    needs_approval = tab.NeedsApproval
                }),
                chatable_tabs = session.ChatableTabs.Select(chat => new
                {
                    id = chat.Id,
                    title = chat.GetTabTitle(),
                    agent = chat.GetAgentKind().ToWireName(),
                    directory = string.IsNullOrWhiteSpace(chat.Directory) ? session.Location.Directory : chat.Directory,
                    conversation_id = chat.GetConversationId(chat.GetAgentKind())
                }),
                file_explorer = session.Explorer.Open
                    ? new { id = session.Explorer.Id, selected_path = session.Explorer.SelectedPath }
                    : null,
                git_diff = session.GitDiff.Open
                    ? new
                    {
                        id = session.GitDiff.Id,
                        scope = session.GitDiff.Scope,
                        view_mode = session.GitDiff.ViewMode,
                        selected_path = session.GitDiff.SelectedPath,
                        repository_root = session.GitDiff.RepositoryRoot
                    }
                    : null,
                dock_groups = DockLayout.Groups(dock).Select(static group => new
                {
                    tabs = group.Tabs,
                    selected_tab_id = group.Selected
                })
            };
        }

        return new
        {
            app = AppChannel.Title,
            channel = AppChannel.Current,
            revision = AppChannel.Revision,
            view = ActiveViewWireName(),
            active_connection_id = state.ActiveConnectionId,
            active_distribution = state.ActiveDistribution,
            wsl_distributions = GetKnownWslDistributions(),
            selection = active?.Id,
            projects_root = state.Preferences.ProjectsRoot,
            cto = new
            {
                tab_id = state.Cto.TabId,
                agent = state.Cto.AgentKind.ToWireName(),
                orchestrator_distribution = state.Cto.OrchestratorDistribution,
                detailed_replies = state.Cto.DetailedReplies,
                screen_access_mode = state.Cto.ScreenAccessMode.ToWireValue(),
                worker_count = state.Cto.Workers.Count,
                running_workers = ctoWorkerManager?.RunningCount ?? 0,
                enabled_project_ids = state.Cto.EnabledProjectIds
            },
            connections = state.Connections.Select(connection => new
            {
                id = connection.Id,
                name = connection.Name,
                host = connection.Host,
                port = connection.Port,
                platform = connection.Platform.ToString().ToLowerInvariant(),
                expanded = !state.Preferences.CollapsedMachineIds.Contains(connection.Id)
            }),
            spaces = state.Spaces.Select(static space => new
            {
                id = space.Id,
                name = space.Name,
                connection_id = space.ConnectionId,
                distribution = space.Distribution,
                expanded = !space.Collapsed
            }),
            projects = state.Projects.Select(project => new
            {
                id = project.Id,
                name = project.Name,
                path = project.Location.Directory,
                space_id = project.SpaceId,
                connection_id = project.Location.ConnectionId,
                distribution = project.Location.Distribution,
                archived = project.IsArchived,
                archived_at = project.ArchivedAt,
                expanded = !project.Collapsed,
                sessions = state.Sessions.Where(session => session.ProjectId == project.Id).Select(Describe)
            }),
            sessions = state.Sessions.Where(static session => session.ProjectId is null).Select(Describe)
        };
    }

    private SpaceState FindSpace(Guid id) =>
        state.Spaces.FirstOrDefault(space => space.Id == id) ?? throw Missing("space");

    private ProjectState FindProject(Guid id) =>
        state.Projects.FirstOrDefault(project => project.Id == id) ?? throw Missing("project");

    private SessionState FindSession(Guid id) =>
        state.Sessions.FirstOrDefault(session => session.Id == id) ?? throw Missing("session");

    private SessionState FindTab(Guid id) =>
        state.Sessions.FirstOrDefault(session =>
            session.Tabs.Any(tab => tab.Id == id) ||
            session.ChatableTabs.Any(tab => tab.Id == id) ||
            session.BrowserTabs.Any(tab => tab.Id == id) ||
            (session.Explorer.Open && session.Explorer.Id == id) ||
            (session.GitDiff.Open && session.GitDiff.Id == id)) ?? throw Missing("tab");

    private (SessionState Session, TerminalTabState Tab, PaneState Pane) FindPane(Guid id)
    {
        foreach (var session in state.Sessions)
        {
            foreach (var tab in session.Tabs)
            {
                if (tab.Root.Panes().FirstOrDefault(pane => pane.Id == id) is { } pane)
                    return (session, tab, pane);
            }
        }
        throw Missing("pane");
    }

    private static InvalidOperationException Missing(string item) =>
        new($"Unknown {item} ID. Refresh mimpli state.");

    private static string? String(JsonElement args, string key) =>
        args.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.String
            ? value.GetString()
            : null;

    private static bool Flag(JsonElement args, string key) =>
        args.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.True;

    private static int Number(JsonElement args, string key, int fallback) =>
        args.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.Number && value.TryGetInt32(out var num)
            ? num
            : fallback;

    private static Guid? Id(JsonElement args, string key) =>
        Guid.TryParse(String(args, key), out var value) ? value : null;

    private static string[]? ParseStringList(JsonElement args, string key)
    {
        if (!args.TryGetProperty(key, out var value) || value.ValueKind != JsonValueKind.Array)
            return null;
        return value.EnumerateArray()
            .Where(static el => el.ValueKind == JsonValueKind.String)
            .Select(static el => el.GetString() ?? "")
            .ToArray();
    }

    private static string CheckedName(string? name)
    {
        var candidate = name?.Trim() ?? "";
        if (candidate.Length is < 1 or > 120 || candidate.Any(char.IsControl))
            throw new InvalidOperationException("Enter a name from 1 to 120 characters.");
        return candidate;
    }
}
