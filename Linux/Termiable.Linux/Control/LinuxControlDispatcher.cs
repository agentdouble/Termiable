using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Termiable.Core.Chatable;
using Termiable.Core.Control;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;
using Termiable.Linux.Browser;
using Termiable.Linux.Dock;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Control;

/// <summary>
/// Full 35-tool <c>mimpli_*</c> workspace + CTO orchestrator control dispatcher + 13-tool <c>browser_*</c> MCP dispatcher.
/// Wire-compatible with macOS <c>Termiable</c>, Windows <c>Mimpli</c>, and <c>Mimpli.Control</c>.
/// </summary>
internal sealed class LinuxControlDispatcher(MainWindow mainWindow)
{
    public async Task<ControlResponse> HandleAsync(ControlRequest request, CancellationToken cancellation)
    {
        if (request.PaneId is Guid ownerPaneId)
        {
            ToolSchemas.Validate(ToolSchemas.Browser, request.Tool, request.Arguments);
            var browserResult = await HandleBrowserToolAsync(ownerPaneId, request, cancellation).ConfigureAwait(false);
            return ControlResponse.Success(browserResult);
        }

        ToolSchemas.Validate(ToolSchemas.Control, request.Tool, request.Arguments);
        var controlResult = await HandleControlToolAsync(request.Tool, request.Arguments, cancellation).ConfigureAwait(false);
        return ControlResponse.Success(controlResult);
    }

    // =========================================================================
    // 13 BROWSER MCP TOOLS (Per-Pane Capability Token + Ownership Isolation)
    // =========================================================================

    private async Task<object> HandleBrowserToolAsync(Guid ownerPaneId, ControlRequest request, CancellationToken cancellation)
    {
        LinuxSessionDock ResolveAuthorizedOwnerDock()
        {
            if (!mainWindow.VerifyBrowserToken(ownerPaneId, request.Token))
                throw new InvalidOperationException("Mimpli rejected an unauthorized browser capability token.");

            var found = mainWindow.FindOpenPane(ownerPaneId)
                ?? throw new InvalidOperationException("The owner terminal pane is no longer open.");

            if (found.Dock.Session.Location.Kind != HostKind.Local)
                throw new InvalidOperationException("Embedded Chrome automation is only available in local sessions.");

            return found.Dock;
        }

        var args = request.Arguments;

        switch (request.Tool)
        {
            case "browser_accounts":
            {
                _ = await GtkUi.InvokeAsync(ResolveAuthorizedOwnerDock).WaitAsync(cancellation);
                if (!PasswordBrokerClient.IsAvailable())
                {
                    return LinuxBrowserAutomation.TextResult(new
                    {
                        accounts = Array.Empty<object>(),
                        available = false,
                        note = "Connecte Password for Agents avec la clé du navigateur Termiable."
                    });
                }

                var brokerReply = await PasswordBrokerClient.SendAsync(
                    "accounts",
                    new { owner = ownerPaneId.ToString("D") },
                    cancellation).ConfigureAwait(false);

                var accounts = brokerReply.TryGetProperty("accounts", out var accEl)
                    ? accEl
                    : JsonSerializer.SerializeToElement(Array.Empty<object>(), ControlWire.Json);
                return LinuxBrowserAutomation.TextResult(new { accounts, available = true });
            }

            case "browser_tabs":
            {
                var tabsPayload = await GtkUi.InvokeAsync(() =>
                {
                    var dock = ResolveAuthorizedOwnerDock();
                    return dock.Session.BrowserTabs
                        .Where(t => t.OwnerPaneId == ownerPaneId)
                        .Select(t => new
                        {
                            id = t.Id,
                            tab = t.Id,
                            tab_id = t.Id,
                            session_id = dock.Session.Id,
                            owner_id = ownerPaneId,
                            owner_pane_id = ownerPaneId,
                            title = t.Title,
                            url = t.Url,
                            needs_approval = t.NeedsApproval,
                            embedded = true
                        })
                        .ToArray();
                }).WaitAsync(cancellation);

                return LinuxBrowserAutomation.TextResult(new { tabs = tabsPayload });
            }

            case "browser_open":
            {
                var url = args.GetProperty("url").GetString()!;
                var (dock, browserPane) = await GtkUi.InvokeAsync(() =>
                {
                    var ownerDock = ResolveAuthorizedOwnerDock();
                    // select: false ensures background agent browser opens never steal terminal focus!
                    var pane = ownerDock.OpenBrowserTab(url, ownerPaneId: ownerPaneId, select: false);
                    return (ownerDock, pane);
                }).WaitAsync(cancellation);

                await browserPane.NavigateAsync(url).WaitAsync(cancellation);

                var openedInfo = await GtkUi.InvokeAsync(() =>
                {
                    _ = ResolveAuthorizedOwnerDock();
                    return new
                    {
                        id = browserPane.Model.Id,
                        tab = browserPane.Model.Id,
                        tab_id = browserPane.Model.Id,
                        session_id = dock.Session.Id,
                        owner_id = ownerPaneId,
                        owner_pane_id = ownerPaneId,
                        title = browserPane.Model.Title,
                        url = browserPane.Model.Url,
                        embedded = true
                    };
                }).WaitAsync(cancellation);

                return LinuxBrowserAutomation.TextResult(openedInfo);
            }

            default:
            {
                var tabId = Guid.Parse(args.GetProperty("tab").GetString()!);
                var (dock, browserPane) = await GtkUi.InvokeAsync(() =>
                {
                    _ = ResolveAuthorizedOwnerDock();
                    var foundTab = mainWindow.FindOpenBrowserTab(tabId)
                        ?? throw new InvalidOperationException("Unknown browser tab.");
                    if (foundTab.Browser.Model.OwnerPaneId != ownerPaneId)
                        throw new InvalidOperationException("Browser tab is not owned by this terminal pane.");
                    return foundTab;
                }).WaitAsync(cancellation);

                if (request.Tool == "browser_close")
                {
                    var closed = await GtkUi.InvokeAsync(() =>
                    {
                        _ = ResolveAuthorizedOwnerDock();
                        if (browserPane.Model.OwnerPaneId != ownerPaneId)
                            throw new InvalidOperationException("Browser tab is not owned by this terminal pane.");
                        return dock.CloseDockTabImmediate(tabId);
                    }).WaitAsync(cancellation);

                    return LinuxBrowserAutomation.TextResult(new { closed, tab = tabId });
                }

                void AuthorizeTab()
                {
                    cancellation.ThrowIfCancellationRequested();
                    if (!mainWindow.VerifyBrowserToken(ownerPaneId, request.Token))
                        throw new InvalidOperationException("Browser capability token was revoked.");
                    if (browserPane.Model.OwnerPaneId != ownerPaneId)
                        throw new InvalidOperationException("Browser tab is no longer owned by this terminal pane.");
                }

                if (request.Tool == "browser_login")
                {
                    var account = args.GetProperty("account").GetString()!;
                    return await LinuxBrowserAutomation.LoginWithBrokerAsync(
                        browserPane,
                        ownerPaneId,
                        account,
                        AuthorizeTab,
                        cancellation).ConfigureAwait(false);
                }

                return await LinuxBrowserAutomation.ActAsync(
                    browserPane,
                    request.Tool,
                    args,
                    AuthorizeTab,
                    cancellation).ConfigureAwait(false);
            }
        }
    }

    // =========================================================================
    // 17 MIMPLI_* WORKSPACE, TERMINAL, DOCK & CHATABLE CONTROL TOOLS
    // =========================================================================

    private async Task<object> HandleControlToolAsync(string tool, JsonElement args, CancellationToken cancellation)
    {
        switch (tool)
        {
            case "mimpli_state":
                return await GtkUi.InvokeAsync(() =>
                {
                    if (Environment.GetEnvironmentVariable("TERMIABLE_SNAPSHOT_FILE") is { Length: > 0 } snapPath)
                        mainWindow.CaptureWindowPng(snapPath);
                    return BuildSnapshot();
                }).WaitAsync(cancellation);

            case "mimpli_space_create":
            {
                EnsureNoUnsupportedWsl(args);
                var name = args.GetProperty("name").GetString()!;
                var connId = OptGuid(args, "connection_id");
                return await GtkUi.InvokeAsync(() =>
                {
                    var space = mainWindow.CreateSpace(name, connId);
                    return (object)new
                    {
                        id = space.Id,
                        name = space.Name,
                        connection_id = space.ConnectionId,
                        distribution = space.Distribution,
                        expanded = !space.Collapsed
                    };
                }).WaitAsync(cancellation);
            }

            case "mimpli_project_create":
            {
                EnsureNoUnsupportedWsl(args);
                var name = args.GetProperty("name").GetString()!;
                var spaceId = OptGuid(args, "space_id");
                var connId = OptGuid(args, "connection_id");
                var proj = await mainWindow.CreateProjectAsync(name, spaceId, connId).WaitAsync(cancellation);
                return await GtkUi.InvokeAsync(() => (object)SummarizeProjectModel(proj)).WaitAsync(cancellation);
            }

            case "mimpli_project_attach":
            {
                EnsureNoUnsupportedWsl(args);
                var path = args.GetProperty("path").GetString()!;
                var spaceId = OptGuid(args, "space_id");
                var connId = OptGuid(args, "connection_id");
                var proj = await mainWindow.AttachProjectAsync(path, spaceId, connId).WaitAsync(cancellation);
                return await GtkUi.InvokeAsync(() => (object)SummarizeProjectModel(proj)).WaitAsync(cancellation);
            }

            case "mimpli_rename":
            {
                var kind = args.GetProperty("kind").GetString()!;
                var id = Guid.Parse(args.GetProperty("id").GetString()!);
                var name = args.GetProperty("name").GetString()!;
                return await GtkUi.InvokeAsync(() => mainWindow.RenameItem(kind, id, name)).WaitAsync(cancellation);
            }

            case "mimpli_move":
            {
                var kind = args.GetProperty("kind").GetString()!;
                var id = Guid.Parse(args.GetProperty("id").GetString()!);
                var destKind = args.GetProperty("destination_kind").GetString()!;
                var destId = OptGuid(args, "destination_id");
                var index = OptInt(args, "index");
                return await GtkUi.InvokeAsync(() => mainWindow.MoveItem(kind, id, destKind, destId, index)).WaitAsync(cancellation);
            }

            case "mimpli_session_create":
            {
                EnsureNoUnsupportedWsl(args);
                var projectId = OptGuid(args, "project_id");
                var spaceId = OptGuid(args, "space_id");
                var name = OptString(args, "name");
                var isolated = OptBool(args, "isolated") ?? false;
                var (session, pane, dirtyWorktree) = await mainWindow.CreateSessionAsync(
                    projectId, spaceId, connectionId: null, name, isolated).WaitAsync(cancellation);

                return await GtkUi.InvokeAsync(() => (object)new
                {
                    session_id = session.Id,
                    tab_id = session.ActiveTab.Id,
                    pane_id = pane.Id,
                    name = session.Name,
                    project_id = session.ProjectId,
                    space_id = session.SpaceId,
                    connection_id = session.Location.ConnectionId,
                    directory = session.Location.Directory,
                    isolated = session.Worktree is not null,
                    branch = session.Worktree?.Branch,
                    dirty_source = dirtyWorktree
                }).WaitAsync(cancellation);
            }

            case "mimpli_select":
            {
                var kind = args.GetProperty("kind").GetString()!;
                var id = Guid.Parse(args.GetProperty("id").GetString()!);
                return await GtkUi.InvokeAsync(() =>
                {
                    switch (kind)
                    {
                        case "machine":
                            if (id == Guid.Empty)
                                mainWindow.SelectMachine(null);
                            else if (mainWindow.State.Connections.Any(c => c.Id == id))
                                mainWindow.SelectMachine(id);
                            else
                                throw new InvalidOperationException($"Unknown machine ID: {id}");
                            break;

                        case "space":
                            mainWindow.SelectSpaceInSidebar(id);
                            break;

                        case "project":
                            mainWindow.SelectProjectInSidebar(id);
                            break;

                        case "session":
                            if (!mainWindow.SelectSession(id, focus: true))
                                throw new InvalidOperationException($"Unknown session ID: {id}");
                            break;

                        case "pane":
                            if (!mainWindow.SelectPaneGlobal(id, focus: true))
                                throw new InvalidOperationException($"Unknown terminal pane ID: {id}");
                            break;

                        case "tab":
                            if (!mainWindow.SelectDockTabGlobal(id, focus: true))
                                throw new InvalidOperationException($"Unknown dock tab ID: {id}");
                            break;

                        default:
                            throw new InvalidOperationException($"Unsupported selection kind: {kind}");
                    }

                    mainWindow.MaybeCaptureAutoScreenshot($"select-{kind}-{id:N}");
                    return BuildSnapshot();
                }).WaitAsync(cancellation);
            }

            case "mimpli_disclosure":
            {
                var kind = args.GetProperty("kind").GetString()!;
                var id = Guid.Parse(args.GetProperty("id").GetString()!);
                var expanded = args.GetProperty("expanded").GetBoolean();
                return await GtkUi.InvokeAsync(() =>
                {
                    mainWindow.SetDisclosure(kind, id, expanded);
                    return (object)new { kind, id, expanded };
                }).WaitAsync(cancellation);
            }

            case "mimpli_view":
            {
                var viewRaw = args.GetProperty("view").GetString()!;
                var targetView = viewRaw switch
                {
                    "projects" => WorkspaceViewKind.Projects,
                    "cto" => WorkspaceViewKind.Cto,
                    "settings" => WorkspaceViewKind.Settings,
                    _ => throw new InvalidOperationException($"Unknown view: {viewRaw}")
                };

                return await GtkUi.InvokeAsync(() =>
                {
                    mainWindow.SwitchView(targetView);
                    mainWindow.MaybeCaptureAutoScreenshot(viewRaw);
                    return (object)new { view = viewRaw };
                }).WaitAsync(cancellation);
            }

            case "mimpli_terminal_read":
            {
                var paneId = Guid.Parse(args.GetProperty("pane_id").GetString()!);
                var lines = Math.Clamp(OptInt(args, "lines") ?? 100, 1, 500);
                return await GtkUi.InvokeAsync(() =>
                {
                    var found = mainWindow.FindOpenPane(paneId);
                    if (found is null)
                    {
                        var existsSaved = mainWindow.State.Sessions
                            .SelectMany(s => s.Tabs)
                            .SelectMany(t => t.Root.Panes())
                            .FirstOrDefault(p => p.Id == paneId);
                        if (existsSaved is null)
                            throw new InvalidOperationException($"Unknown terminal pane ID: {paneId}");

                        return (object)new
                        {
                            pane_id = paneId,
                            state = "saved",
                            running = false,
                            directory = existsSaved.Directory ?? "",
                            lines = 0,
                            text = ""
                        };
                    }

                    var pane = found.Value.Pane;
                    var text = pane.ReadText(lines);
                    return new
                    {
                        pane_id = paneId,
                        state = pane.StateName,
                        running = pane.IsRunning,
                        directory = pane.CurrentDirectory,
                        lines,
                        text
                    };
                }).WaitAsync(cancellation);
            }

            case "mimpli_terminal_send":
            {
                var paneId = Guid.Parse(args.GetProperty("pane_id").GetString()!);
                var text = args.GetProperty("text").GetString()!;
                var submit = OptBool(args, "submit") ?? false;
                return await GtkUi.InvokeAsync(() =>
                {
                    var found = FindOrMaterializePane(paneId);
                    if (!found.Pane.IsRunning)
                        throw new InvalidOperationException("Terminal pane is not currently running. Select it first to start it.");

                    var payload = submit ? text + "\r" : text;
                    var sent = found.Pane.SendInput(payload);
                    if (!sent)
                        throw new InvalidOperationException("Failed to deliver input to terminal pane.");

                    return (object)new
                    {
                        pane_id = paneId,
                        delivered = true,
                        bytes = Encoding.UTF8.GetByteCount(payload),
                        submit
                    };
                }).WaitAsync(cancellation);
            }

            case "mimpli_terminal_split":
            {
                var paneId = Guid.Parse(args.GetProperty("pane_id").GetString()!);
                var direction = args.GetProperty("direction").GetString()!;
                var vertical = string.Equals(direction, "down", StringComparison.Ordinal);

                var source = await GtkUi.InvokeAsync(() => FindOrMaterializePane(paneId)).WaitAsync(cancellation);
                var inheritedDir = await source.Pane.QueryLiveSplitDirectoryAsync().WaitAsync(cancellation);

                return await GtkUi.InvokeAsync(() =>
                {
                    var created = source.Dock.SplitPaneImmediate(paneId, vertical, inheritedDir)
                        ?? throw new InvalidOperationException("Unable to split terminal pane.");
                    var tab = source.Dock.Session.Tabs.First(t => t.Root.Panes().Any(p => p.Id == created.Id));
                    return (object)new
                    {
                        session_id = source.Dock.Session.Id,
                        tab_id = tab.Id,
                        pane_id = created.Id,
                        direction,
                        directory = created.Directory ?? inheritedDir
                    };
                }).WaitAsync(cancellation);
            }

            case "mimpli_terminal_tab_create":
            {
                var sessionId = Guid.Parse(args.GetProperty("session_id").GetString()!);
                return await GtkUi.InvokeAsync(() =>
                {
                    var session = mainWindow.State.Sessions.FirstOrDefault(s => s.Id == sessionId)
                        ?? throw new InvalidOperationException($"Unknown session ID: {sessionId}");
                    var dock = mainWindow.EnsureSessionDock(session);
                    var tab = dock.OpenTerminalTab();
                    var pane = tab.ActivePane;
                    return (object)new
                    {
                        session_id = session.Id,
                        tab_id = tab.Id,
                        pane_id = pane.Id,
                        name = tab.Name,
                        directory = pane.Directory ?? session.Location.Directory
                    };
                }).WaitAsync(cancellation);
            }

            case "mimpli_chatable_open":
            {
                var mode = OptString(args, "mode");
                if (string.Equals(mode, "cto", StringComparison.OrdinalIgnoreCase))
                {
                    return await GtkUi.InvokeAsync(() =>
                    {
                        mainWindow.SwitchView(WorkspaceViewKind.Cto);
                        var promptArg = OptString(args, "prompt");
                        if (!string.IsNullOrWhiteSpace(promptArg))
                            mainWindow.EnsureCtoView().SubmitExternalPrompt(promptArg);
                        return (object)new
                        {
                            id = mainWindow.State.Cto.TabId,
                            tab_id = mainWindow.State.Cto.TabId,
                            mode = "cto",
                            agent = mainWindow.State.Cto.AgentKind.ToWireName()
                        };
                    }).WaitAsync(cancellation);
                }

                var sessionId = OptGuid(args, "session_id");
                var paneId = OptGuid(args, "pane_id");
                var directory = OptString(args, "directory");
                var agentRaw = OptString(args, "agent");
                var prompt = OptString(args, "prompt");
                var split = OptBool(args, "split") ?? false;

                return await GtkUi.InvokeAsync(() =>
                {
                    SessionState? targetSession = null;
                    if (sessionId.HasValue)
                    {
                        targetSession = mainWindow.State.Sessions.FirstOrDefault(s => s.Id == sessionId.Value)
                            ?? throw new InvalidOperationException($"Unknown session ID: {sessionId.Value}");
                    }
                    else if (paneId.HasValue)
                    {
                        targetSession = mainWindow.State.Sessions.FirstOrDefault(s =>
                            s.Tabs.Any(t => t.Root.Panes().Any(p => p.Id == paneId.Value)))
                            ?? throw new InvalidOperationException($"Unknown pane ID: {paneId.Value}");
                    }
                    else if (mainWindow.State.SelectedSession is { } selId)
                    {
                        targetSession = mainWindow.State.Sessions.FirstOrDefault(s => s.Id == selId);
                    }
                    targetSession ??= mainWindow.State.Sessions.FirstOrDefault()
                        ?? throw new InvalidOperationException("No session is open. Create a session first.");

                    var dock = mainWindow.EnsureSessionDock(targetSession);
                    var parsedAgent = !string.IsNullOrWhiteSpace(agentRaw)
                        ? ChatableAgentExtensions.ParseAgent(agentRaw)
                        : (ChatableAgentKind?)null;

                    var chatTab = dock.OpenChatableTab(
                        directory: directory,
                        agent: parsedAgent,
                        initialPrompt: prompt,
                        sourcePaneId: paneId,
                        splitBeside: split);

                    mainWindow.SelectSession(targetSession.Id, focus: true);
                    return (object)new
                    {
                        session_id = targetSession.Id,
                        tab_id = chatTab.Id,
                        id = chatTab.Id,
                        title = chatTab.GetTabTitle(),
                        agent = chatTab.Agent,
                        directory = chatTab.Directory,
                        split
                    };
                }).WaitAsync(cancellation);
            }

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
            case "mimpli_cto_worker_list":
            case "mimpli_cto_worker_read":
            case "mimpli_cto_worker_stop":
            case "mimpli_cto_worker_remove":
            case "mimpli_cto_memory_read":
            case "mimpli_cto_memory_update":
            case "mimpli_cto_kanban_create":
            case "mimpli_cto_kanban_list":
            case "mimpli_cto_kanban_read":
            case "mimpli_cto_kanban_status":
            case "mimpli_cto_kanban_update":
            case "mimpli_cto_peekaboo":
                return await HandleCtoToolAsync(tool, args, cancellation).ConfigureAwait(false);

            case "mimpli_tab_move":
            {
                var tabId = Guid.Parse(args.GetProperty("tab_id").GetString()!);
                var targetTabId = Guid.Parse(args.GetProperty("target_tab_id").GetString()!);
                var positionRaw = args.GetProperty("position").GetString()!;
                var edge = positionRaw switch
                {
                    "left" => DropEdge.Left,
                    "right" => DropEdge.Right,
                    "top" => DropEdge.Top,
                    "bottom" => DropEdge.Bottom,
                    "center" => DropEdge.Center,
                    _ => throw new InvalidOperationException($"Unknown tab move position: {positionRaw}")
                };

                return await GtkUi.InvokeAsync(() =>
                {
                    var session = mainWindow.State.Sessions.FirstOrDefault(s =>
                        DockLayout.ValidTabs(s).Contains(tabId) && DockLayout.ValidTabs(s).Contains(targetTabId))
                        ?? throw new InvalidOperationException("Both tab_id and target_tab_id must belong to the same session.");

                    var dock = mainWindow.EnsureSessionDock(session);
                    var root = DockLayout.Ensure(session);
                    var targetGroup = DockLayout.FindLeaf(root, targetTabId)
                        ?? throw new InvalidOperationException("Target tab group was not found.");

                    dock.MoveTabToEdge(tabId, targetGroup, edge);
                    return BuildSnapshot();
                }).WaitAsync(cancellation);
            }

            case "mimpli_remove":
            {
                var kind = args.GetProperty("kind").GetString()!;
                var id = Guid.Parse(args.GetProperty("id").GetString()!);
                return await mainWindow.RemoveItemAsync(kind, id).WaitAsync(cancellation);
            }

            default:
                throw new InvalidOperationException($"Unsupported control tool: {tool}");
        }
    }

    // =========================================================================
    // FULL CONTROL SNAPSHOT BUILDER (100% Wire Parity with Mimpli.Control)
    // =========================================================================

    public object BuildSnapshot()
    {
        var state = mainWindow.State;
        var viewWire = mainWindow.ActiveView switch
        {
            WorkspaceViewKind.Cto => "cto",
            WorkspaceViewKind.Settings => "settings",
            WorkspaceViewKind.ArchivedProjects => "archived",
            _ => "projects"
        };

        object? selection = mainWindow.SelectedItemId is { } selId
            ? new { kind = mainWindow.SelectedItemKind, id = selId }
            : null;

        return new
        {
            app = AppChannel.DisplayName,
            channel = mainWindow.Channel,
            revision = string.IsNullOrWhiteSpace(AppChannel.Revision) ? "dev" : AppChannel.Revision,
            view = viewWire,
            active_connection_id = state.ActiveConnectionId,
            projects_root = state.Preferences.ProjectsRoot,
            selection,
            cto = new
            {
                tab_id = state.Cto.TabId,
                agent = state.Cto.AgentKind.ToWireName(),
                enabled_projects_count = CtoProjectControl.CountEnabledTargets(state),
                workers_count = state.Cto.Workers.Count
            },
            connections = state.Connections.Select(c => new
            {
                id = c.Id,
                name = c.Name,
                host = c.Host,
                user = c.User,
                port = c.Port,
                projects_root = c.ProjectsRoot,
                active = state.ActiveConnectionId == c.Id,
                expanded = !state.Preferences.CollapsedMachineIds.Contains(c.Id)
            }).ToArray(),
            spaces = state.Spaces.Select(s => new
            {
                id = s.Id,
                name = s.Name,
                connection_id = s.ConnectionId,
                distribution = s.Distribution,
                expanded = !s.Collapsed
            }).ToArray(),
            projects = state.Projects.Select(SummarizeProjectModel).ToArray(),
            sessions = state.Sessions.Where(s => s.ProjectId is null).Select(BuildSessionSnapshot).ToArray()
        };
    }

    private object SummarizeProjectModel(ProjectState p)
    {
        var projSessions = mainWindow.State.Sessions
            .Where(s => s.ProjectId == p.Id)
            .Select(BuildSessionSnapshot)
            .ToArray();

        return new
        {
            id = p.Id,
            name = p.Name,
            path = p.Location.Directory,
            space_id = p.SpaceId,
            connection_id = p.Location.ConnectionId,
            distribution = p.Location.Distribution,
            archived = p.IsArchived,
            expanded = !p.Collapsed,
            sessions = projSessions
        };
    }

    private object BuildSessionSnapshot(SessionState session)
    {
        var openDock = mainWindow.OpenSessionDocks.GetValueOrDefault(session.Id);
        var rootDock = DockLayout.Ensure(session);
        var groups = DockLayout.Groups(rootDock).ToArray();
        var visibleTabs = groups.Select(g => g.Selected).OfType<Guid>().ToHashSet();
        var focusedTab = session.FocusedDockTab ?? session.SelectedTab ?? session.ActiveTab.Id;
        var isSelectedSession = mainWindow.State.SelectedSession == session.Id;

        return new
        {
            id = session.Id,
            name = session.Name,
            title = !string.IsNullOrWhiteSpace(session.Conversation) ? session.Conversation : session.Name,
            project_id = session.ProjectId,
            space_id = session.SpaceId,
            connection_id = session.Location.ConnectionId,
            distribution = session.Location.Distribution,
            directory = openDock?.FocusedWorkingDirectory() ?? session.Location.Directory,
            open = openDock is not null,
            selected_tab_id = focusedTab,
            dock_groups = groups.Select(g => new
            {
                id = g.Id,
                tabs = g.Tabs.ToArray(),
                selected_tab_id = g.Selected,
                active = g.Tabs.Contains(focusedTab)
            }).ToArray(),
            // Expose BOTH owner_pane_id and owner_id for full macOS + Windows + MCP wire compatibility!
            chrome_tabs = session.BrowserTabs.Select(b => new
            {
                id = b.Id,
                title = b.Title,
                url = b.Url,
                owner_pane_id = b.OwnerPaneId,
                owner_id = b.OwnerPaneId,
                selected = visibleTabs.Contains(b.Id) || focusedTab == b.Id,
                needs_approval = b.NeedsApproval
            }).ToArray(),
            chatable_tabs = session.ChatableTabs.Select(c => new
            {
                id = c.Id,
                title = c.GetTabTitle(),
                agent = c.Agent,
                directory = string.IsNullOrWhiteSpace(c.Directory) ? session.Location.Directory : c.Directory,
                selected = visibleTabs.Contains(c.Id) || focusedTab == c.Id
            }).ToArray(),
            file_explorer = session.Explorer.Open
                ? new
                {
                    id = session.Explorer.Id,
                    selected = visibleTabs.Contains(session.Explorer.Id) || focusedTab == session.Explorer.Id
                }
                : null,
            git_diff = session.GitDiff.Open
                ? new
                {
                    id = session.GitDiff.Id,
                    selected = visibleTabs.Contains(session.GitDiff.Id) || focusedTab == session.GitDiff.Id
                }
                : null,
            tabs = session.Tabs.Select(t =>
            {
                var selectedPaneId = t.SelectedPane ?? t.ActivePane.Id;
                return new
                {
                    id = t.Id,
                    name = t.Name,
                    selected = session.ActiveTab.Id == t.Id || visibleTabs.Contains(t.Id),
                    panes = t.Root.Panes().Select(p =>
                    {
                        var live = openDock?.TerminalPanes.GetValueOrDefault(p.Id);
                        return new
                        {
                            id = p.Id,
                            tab_id = t.Id,
                            state = live?.StateName ?? "saved",
                            running = live?.IsRunning ?? false,
                            focused = isSelectedSession && focusedTab == t.Id && selectedPaneId == p.Id,
                            agent = live?.ProgramApplication ?? p.EffectiveConversation?.Agent,
                            directory = live?.CurrentDirectory ?? p.Directory ?? session.Location.Directory
                        };
                    }).ToArray()
                };
            }).ToArray()
        };
    }

    private (LinuxSessionDock Dock, Terminal.LinuxTerminalPane Pane) FindOrMaterializePane(Guid paneId)
    {
        if (mainWindow.FindOpenPane(paneId) is { } open)
            return open;

        var ownerSession = mainWindow.State.Sessions.FirstOrDefault(s =>
            s.Tabs.Any(t => t.Root.Panes().Any(p => p.Id == paneId)))
            ?? throw new InvalidOperationException($"Unknown terminal pane ID: {paneId}");

        var dock = mainWindow.EnsureSessionDock(ownerSession);
        if (!dock.TerminalPanes.TryGetValue(paneId, out var pane))
            throw new InvalidOperationException($"Terminal pane {paneId} could not be materialized.");
        return (dock, pane);
    }

    private static void EnsureNoUnsupportedWsl(JsonElement args)
    {
        if (OptString(args, "distribution") is { Length: > 0 })
            throw new InvalidOperationException("WSL distributions are only available on Windows; use local folders or connection_id on Linux.");
    }

    private async Task<object> HandleCtoToolAsync(string tool, JsonElement args, CancellationToken cancellation)
    {
        var requestedTabId = OptGuid(args, "tab_id");
        var activeTabId = await GtkUi.InvokeAsync(() => mainWindow.State.Cto.TabId).WaitAsync(cancellation);
        if (requestedTabId is Guid tid && tid != activeTabId)
            throw new InvalidOperationException($"Unknown CTO tab_id: {tid:D}. Active CTO tab_id is {activeTabId:D}.");

        switch (tool)
        {
            case "mimpli_cto_state":
            {
                var limit = Math.Clamp(OptInt(args, "limit") ?? 80, 1, 200);
                return await GtkUi.InvokeAsync(() =>
                {
                    var state = mainWindow.State;
                    var view = mainWindow.EnsureCtoView();
                    var manager = mainWindow.EnsureCtoWorkerManager();
                    var workers = manager.Workers;
                    var slice = view.TranscriptMessages.TakeLast(limit).Select(m => new
                    {
                        id = m.Id.ToString("D"),
                        role = m.Role.ToString().ToLowerInvariant(),
                        text = m.Role == ChatableMessageRole.User
                            ? m.Text
                            : CtoGoalMarkerFilter.StripInternalGoalComments(m.Text),
                        agent = m.Agent?.ToWireName(),
                        error = string.IsNullOrWhiteSpace(m.Error) ? null : m.Error,
                        created_at = m.CreatedAt.ToUniversalTime().ToString("O")
                    }).ToArray();

                    return (object)new
                    {
                        tab_id = state.Cto.TabId.ToString("D"),
                        title = "CTO",
                        agent = state.Cto.AgentKind.ToWireName(),
                        model = state.Cto.GetModelOverride(state.Cto.AgentKind),
                        effort = state.Cto.GetEffortOverride(state.Cto.AgentKind),
                        running = view.IsRunning,
                        streaming_activity = view.LiveStreamingActivity,
                        detailed_replies = state.Cto.DetailedReplies,
                        kanban_mode = state.Cto.KanbanMode,
                        queued_prompts = view.QueuedPrompts.Select(static q => q.Text).ToArray(),
                        accepts_images = true,
                        supports_tts = false,
                        enabled_projects_count = CtoProjectControl.CountEnabledTargets(state),
                        active_workers_count = workers.Count(static w => w.Lifecycle == CtoWorkerLifecycle.Active),
                        attention_workers_count = workers.Count(static w => w.Lifecycle == CtoWorkerLifecycle.Attention),
                        closed_workers_count = workers.Count(static w => w.Lifecycle == CtoWorkerLifecycle.Closed),
                        messages = slice,
                        workers = workers.Select(static w => w.ToControlDictionary(includeTranscript: false)).ToArray(),
                        project_sections = CtoProjectControl.BuildProjectSectionsPayload(state)
                    };
                }).WaitAsync(cancellation);
            }

            case "mimpli_cto_send":
            {
                var prompt = (OptString(args, "prompt") ?? "").Trim();
                var images = OptStringArray(args, "image_paths");
                if (prompt.Length == 0 && images.Length == 0)
                    throw new InvalidOperationException("Le message CTO ne peut pas être vide.");

                return await GtkUi.InvokeAsync(() =>
                {
                    var view = mainWindow.EnsureCtoView();
                    view.SubmitExternalPrompt(prompt, images);
                    return (object)new
                    {
                        tab_id = mainWindow.State.Cto.TabId.ToString("D"),
                        accepted = true,
                        running = view.IsRunning,
                        queued_count = view.QueuedPrompts.Count
                    };
                }).WaitAsync(cancellation);
            }

            case "mimpli_cto_stop":
            {
                return await GtkUi.InvokeAsync(() =>
                {
                    var view = mainWindow.EnsureCtoView();
                    view.StopCurrentTurn();
                    return (object)new
                    {
                        tab_id = mainWindow.State.Cto.TabId.ToString("D"),
                        running = view.IsRunning
                    };
                }).WaitAsync(cancellation);
            }

            case "mimpli_cto_memory_read":
            case "mimpli_cto_memory_update":
            {
                var (target, tabId) = await GtkUi.InvokeAsync(() =>
                    (CtoStrategyControl.ResolveTarget(mainWindow.State, args), mainWindow.State.Cto.TabId)).WaitAsync(cancellation);
                return await Task.Run(() => CtoStrategyControl.Run(tool, args, target, tabId, CtoStrategyMemory.Shared), cancellation)
                    .ConfigureAwait(false);
            }

            case "mimpli_cto_kanban_create":
            case "mimpli_cto_kanban_list":
            case "mimpli_cto_kanban_read":
            case "mimpli_cto_kanban_status":
            case "mimpli_cto_kanban_update":
            {
                var request = await GtkUi.InvokeAsync(() =>
                    CtoKanbanBridge.RunAsync(tool, args, mainWindow.State, CtoFactoryStudioClient.Shared, cancellation)).WaitAsync(cancellation);
                return await request.ConfigureAwait(false);
            }

            case "mimpli_cto_project_list":
                return await GtkUi.InvokeAsync(() =>
                    CtoProjectControl.BuildProjectListPayload(mainWindow.State)).WaitAsync(cancellation);

            case "mimpli_cto_project_search":
                return await CtoProjectControl.SearchAsync(
                    mainWindow.State,
                    OptString(args, "query"),
                    OptString(args, "source"),
                    OptString(args, "parent_path"),
                    OptInt(args, "limit") ?? 25,
                    cancellation).ConfigureAwait(false);

            case "mimpli_cto_project_create":
            {
                var name = args.GetProperty("name").GetString()!;
                var parentPath = OptString(args, "parent_path");
                var connId = OptGuid(args, "connection_id");
                var enabled = OptBool(args, "enabled") ?? true;
                var (_, payload) = await CtoProjectControl.CreateProjectAsync(
                    mainWindow.State, name, parentPath, connId, enabled, cancellation).ConfigureAwait(false);
                await GtkUi.InvokeAsync(mainWindow.RefreshCtoViewsAfterWorkspaceChange).WaitAsync(cancellation);
                return payload;
            }

            case "mimpli_cto_project_add":
            {
                var path = OptString(args, "path");
                var github = OptString(args, "github");
                var parentPath = OptString(args, "parent_path");
                var connId = OptGuid(args, "connection_id");
                var explicitEnabled = OptBool(args, "enabled");
                var (_, payload) = await CtoProjectControl.AddProjectAsync(
                    mainWindow.State, path, github, parentPath, connId, explicitEnabled, cancellation).ConfigureAwait(false);
                await GtkUi.InvokeAsync(mainWindow.RefreshCtoViewsAfterWorkspaceChange).WaitAsync(cancellation);
                return payload;
            }

            case "mimpli_cto_project_toggle":
            case "mimpli_cto_project_set_enabled":
            {
                var targetId = OptGuid(args, "target_id");
                var path = OptString(args, "path");
                var connId = OptGuid(args, "connection_id");
                var desired = OptBool(args, "enabled");
                return await GtkUi.InvokeAsync(() =>
                {
                    var payload = CtoProjectControl.ToggleOrSetEnabled(
                        mainWindow.State, targetId, path, connId, desired);
                    mainWindow.RefreshCtoViewsAfterWorkspaceChange();
                    return payload;
                }).WaitAsync(cancellation);
            }

            case "mimpli_cto_project_archive":
            {
                var targetId = Guid.Parse(args.GetProperty("target_id").GetString()!);
                var archived = args.GetProperty("archived").GetBoolean();
                return await GtkUi.InvokeAsync(() =>
                {
                    var project = CtoProjectControl.ArchiveOrRestore(mainWindow.State, targetId, archived);
                    mainWindow.OnProjectArchiveChangedFromCto(project, archived);
                    mainWindow.RefreshCtoViewsAfterWorkspaceChange();
                    return CtoProjectControl.BuildProjectResponse(mainWindow.State, project);
                }).WaitAsync(cancellation);
            }

            case "mimpli_cto_project_remove":
            {
                var targetId = Guid.Parse(args.GetProperty("target_id").GetString()!);
                var extraRemoval = await GtkUi.InvokeAsync<object?>(() =>
                {
                    var extra = mainWindow.State.Cto.ExtraTargets.FirstOrDefault(t => t.Id == targetId);
                    if (extra is null) return null;
                    mainWindow.State.Cto.ExtraTargets.Remove(extra);
                    mainWindow.RefreshCtoViewsAfterWorkspaceChange();
                    return new
                    {
                        tab_id = mainWindow.State.Cto.TabId.ToString("D"),
                        target_id = extra.Id.ToString("D"),
                        name = extra.FolderName,
                        label = extra.EffectiveLabel,
                        path = extra.Directory,
                        machine = CtoProjectControl.MachineLabelFor(mainWindow.State, extra.Location),
                        connection_id = extra.ConnectionId?.ToString("D"),
                        is_local = extra.HostKind == HostKind.Local,
                        is_project = false,
                        removed = true,
                        files_retained = true,
                        enabled_projects_count = CtoProjectControl.CountEnabledTargets(mainWindow.State)
                    };
                }).WaitAsync(cancellation);
                if (extraRemoval is not null)
                    return extraRemoval;

                var meta = await GtkUi.InvokeAsync(() =>
                {
                    var project = mainWindow.State.Projects.FirstOrDefault(p => p.Id == targetId)
                        ?? throw new InvalidOperationException($"Projet CTO introuvable : {targetId:D}.");
                    return (
                        Name: project.Name,
                        Label: CtoProjectControl.ProjectLabelFor(mainWindow.State, project),
                        Path: project.Location.Directory,
                        Machine: CtoProjectControl.MachineLabelFor(mainWindow.State, project.Location),
                        ConnId: project.Location.ConnectionId?.ToString("D"),
                        IsLocal: project.Location.Kind == HostKind.Local);
                }).WaitAsync(cancellation);

                await mainWindow.RemoveItemAsync("project", targetId).WaitAsync(cancellation);
                return await GtkUi.InvokeAsync(() =>
                {
                    mainWindow.State.Cto.EnabledProjectIds.Remove(targetId);
                    mainWindow.RefreshCtoViewsAfterWorkspaceChange();
                    return (object)new
                    {
                        tab_id = mainWindow.State.Cto.TabId.ToString("D"),
                        target_id = targetId.ToString("D"),
                        name = meta.Name,
                        label = meta.Label,
                        path = meta.Path,
                        machine = meta.Machine,
                        connection_id = meta.ConnId,
                        is_local = meta.IsLocal,
                        is_project = true,
                        removed = true,
                        files_retained = true,
                        enabled_projects_count = CtoProjectControl.CountEnabledTargets(mainWindow.State)
                    };
                }).WaitAsync(cancellation);
            }

            case "mimpli_cto_worker_spawn":
            {
                var manager = await GtkUi.InvokeAsync(mainWindow.EnsureCtoWorkerManager).WaitAsync(cancellation);
                var record = await manager.SpawnWorkerAsync(new CtoWorkerSpawnOptions(
                    Prompt: OptString(args, "prompt") ?? "",
                    Name: OptString(args, "name"),
                    Path: OptString(args, "path"),
                    Agent: ChatableAgentExtensions.TryParseAgent(OptString(args, "agent")),
                    Model: OptString(args, "model"),
                    Effort: OptString(args, "effort"),
                    Isolated: OptBool(args, "isolated") ?? false,
                    TargetId: OptGuid(args, "target_id"),
                    ConnectionId: OptGuid(args, "connection_id"),
                    ComputerUse: OptBool(args, "computer_use") ?? false), cancellation).ConfigureAwait(false);
                return record.ToControlDictionary(includeTranscript: false);
            }

            case "mimpli_cto_worker_send":
            {
                var workerId = Guid.Parse(args.GetProperty("worker_id").GetString()!);
                var prompt = args.GetProperty("prompt").GetString()!;
                var agent = ChatableAgentExtensions.TryParseAgent(OptString(args, "agent"));
                var model = OptString(args, "model");
                var effort = OptString(args, "effort");
                return await GtkUi.InvokeAsync(() =>
                    (object)mainWindow.EnsureCtoWorkerManager().SendToWorker(workerId, prompt, agent, model, effort).ToControlDictionary(includeTranscript: false))
                    .WaitAsync(cancellation);
            }

            case "mimpli_cto_worker_list":
            {
                return await GtkUi.InvokeAsync(() =>
                {
                    var state = mainWindow.State;
                    var manager = mainWindow.EnsureCtoWorkerManager();
                    return (object)new
                    {
                        tab_id = state.Cto.TabId.ToString("D"),
                        screen_access_mode = state.Cto.ScreenAccessMode.ToWireValue(),
                        targets = CtoProjectControl.BuildEnabledTargets(state).Select(static t => new
                        {
                            target_id = t.Id.ToString("D"),
                            label = t.EffectiveLabel,
                            directory = t.Directory,
                            host_kind = t.HostKind.ToString().ToLowerInvariant(),
                            connection_id = t.ConnectionId
                        }).ToArray(),
                        workers = manager.Workers.Select(static w => w.ToControlDictionary(includeTranscript: false)).ToArray()
                    };
                }).WaitAsync(cancellation);
            }

            case "mimpli_cto_worker_read":
            {
                var workerId = Guid.Parse(args.GetProperty("worker_id").GetString()!);
                var maxChars = Math.Clamp(OptInt(args, "max_chars") ?? 8000, 500, 60_000);
                return await GtkUi.InvokeAsync(() =>
                {
                    var worker = mainWindow.EnsureCtoWorkerManager().FindWorker(workerId)
                        ?? throw new InvalidOperationException($"Worker CTO introuvable : {workerId:D}");
                    return (object)worker.ToControlDictionary(includeTranscript: true, maxChars: maxChars);
                }).WaitAsync(cancellation);
            }

            case "mimpli_cto_worker_stop":
            {
                var workerId = Guid.Parse(args.GetProperty("worker_id").GetString()!);
                return await GtkUi.InvokeAsync(() =>
                    (object)mainWindow.EnsureCtoWorkerManager().StopWorker(workerId).ToControlDictionary(includeTranscript: false))
                    .WaitAsync(cancellation);
            }

            case "mimpli_cto_worker_remove":
            {
                var workerId = Guid.Parse(args.GetProperty("worker_id").GetString()!);
                return await GtkUi.InvokeAsync(() =>
                {
                    mainWindow.EnsureCtoWorkerManager().RemoveWorker(workerId);
                    return (object)new { worker_id = workerId.ToString("D"), removed = true };
                }).WaitAsync(cancellation);
            }

            case "mimpli_cto_peekaboo":
            {
                var pkArgs = OptStringArray(args, "args");
                var mode = await GtkUi.InvokeAsync(() => mainWindow.State.Cto.ScreenAccessMode).WaitAsync(cancellation);
                var exec = await CtoPeekabooBridge.RunAsync(pkArgs, mode, cancellation: cancellation).ConfigureAwait(false);
                return exec.ToControlDictionary(activeTabId);
            }

            default:
                throw new InvalidOperationException($"Unsupported CTO control tool: {tool}");
        }
    }

    private static string[] OptStringArray(JsonElement args, string key)
    {
        if (!args.TryGetProperty(key, out var v) || v.ValueKind != JsonValueKind.Array)
            return [];
        return v.EnumerateArray()
            .Where(static e => e.ValueKind == JsonValueKind.String)
            .Select(static e => e.GetString()!)
            .ToArray();
    }

    private static string? OptString(JsonElement args, string key) =>
        args.TryGetProperty(key, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;

    private static Guid? OptGuid(JsonElement args, string key) =>
        OptString(args, key) is { Length: > 0 } raw && Guid.TryParse(raw, out var id) ? id : null;

    private static int? OptInt(JsonElement args, string key) =>
        args.TryGetProperty(key, out var v) && v.ValueKind == JsonValueKind.Number && v.TryGetInt32(out var n) ? n : null;

    private static bool? OptBool(JsonElement args, string key) =>
        args.TryGetProperty(key, out var v) && v.ValueKind is JsonValueKind.True or JsonValueKind.False ? v.GetBoolean() : null;
}
