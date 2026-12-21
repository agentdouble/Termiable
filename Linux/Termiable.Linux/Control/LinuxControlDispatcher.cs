using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Termiable.Core.Chatable;
using Termiable.Core.Control;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Kanban;
using Termiable.Core.Workspace;
using Termiable.Linux.Browser;
using Termiable.Linux.Dock;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Control;

/// <summary>
/// Full 21-tool <c>mimpli_*</c> workspace control dispatcher + 13-tool <c>browser_*</c> MCP automation dispatcher.
/// Wire-compatible with macOS <c>Termiable</c> and <c>Mimpli.Control</c>.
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
    // 21 MIMPLI_* WORKSPACE, TERMINAL, DOCK, CHATABLE & KANBAN CONTROL TOOLS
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
                    "kanban" => WorkspaceViewKind.Kanban,
                    "factory" => WorkspaceViewKind.Factory,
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

            case "mimpli_kanban_list":
                return await HandleKanbanListAsync(args, cancellation).ConfigureAwait(false);

            case "mimpli_kanban_create":
                return await HandleKanbanCreateAsync(args, cancellation).ConfigureAwait(false);

            case "mimpli_kanban_update":
                return await HandleKanbanUpdateAsync(args, cancellation).ConfigureAwait(false);

            case "mimpli_kanban_delete":
                return await HandleKanbanDeleteAsync(args, cancellation).ConfigureAwait(false);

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
    // KANBAN CONTROL HANDLERS (Local flock KanbanStore + SSH RemoteKanbanBridge)
    // =========================================================================

    private async Task<object> HandleKanbanListAsync(JsonElement args, CancellationToken cancellation)
    {
        var filterProjId = OptGuid(args, "project_id");
        var filterProjPath = OptString(args, "project_path");
        var filterStatus = OptString(args, "status");

        var (target, resolvedPath, localStore) = await GtkUi.InvokeAsync(() =>
        {
            var tgt = KanbanMachineTarget.FromPreferences(mainWindow.State.Preferences, mainWindow.State.Connections);
            var path = filterProjPath;
            if (string.IsNullOrWhiteSpace(path) && filterProjId.HasValue)
                path = mainWindow.State.Projects.FirstOrDefault(p => p.Id == filterProjId.Value)?.Location.Directory;
            return (tgt, path, mainWindow.LocalKanbanStore);
        }).WaitAsync(cancellation);

        KanbanBoardDocument doc;
        string kanbanFile;
        if (target.IsLocal)
        {
            doc = localStore.Load().Document;
            kanbanFile = localStore.FilePath;
        }
        else
        {
            var loaded = await RemoteKanbanBridge.Shared.LoadAsync(target, cancellation: cancellation).ConfigureAwait(false);
            doc = loaded.Board ?? new KanbanBoardDocument();
            kanbanFile = loaded.KanbanFile;
        }

        IEnumerable<KanbanTicket> query = doc.Tickets;
        if (!string.IsNullOrWhiteSpace(filterStatus))
        {
            var parsedStatus = KanbanStatusExtensions.ParseStatus(filterStatus);
            query = query.Where(t => t.Status == parsedStatus);
        }

        if (filterProjId.HasValue || !string.IsNullOrWhiteSpace(resolvedPath))
        {
            var normPath = !string.IsNullOrWhiteSpace(resolvedPath)
                ? KanbanTicket.StandardizeStoredPath(resolvedPath)
                : null;
            query = query.Where(t =>
                (filterProjId.HasValue && t.ProjectId == filterProjId.Value) ||
                (normPath is not null && !string.IsNullOrWhiteSpace(t.ProjectPath) &&
                 string.Equals(KanbanTicket.StandardizeStoredPath(t.ProjectPath), normPath, StringComparison.Ordinal)));
        }

        var list = query.Select(SerializeKanbanTicket).ToArray();
        return new
        {
            kanban_file = kanbanFile,
            machine = target.DisplayName,
            connection_id = target.ConnectionId,
            pause = new { all = doc.Pause.All, projects = doc.Pause.Projects },
            count = list.Length,
            tickets = list
        };
    }

    private async Task<object> HandleKanbanCreateAsync(JsonElement args, CancellationToken cancellation)
    {
        var title = args.GetProperty("title").GetString()!;
        var description = OptString(args, "description") ?? "";
        var requestText = string.IsNullOrWhiteSpace(description) ? title.Trim() : $"{title.Trim()}\n\n{description.Trim()}";
        var status = OptString(args, "status") is { } stRaw ? KanbanStatusExtensions.ParseStatus(stRaw) : KanbanStatus.Todo;

        var (target, draft, localStore) = await GtkUi.InvokeAsync(() =>
        {
            var tgt = KanbanMachineTarget.FromPreferences(mainWindow.State.Preferences, mainWindow.State.Connections);
            var projId = OptGuid(args, "project_id");
            var projPath = OptString(args, "project_path");
            string? projName = null;

            if (projId.HasValue && mainWindow.State.Projects.FirstOrDefault(p => p.Id == projId.Value) is { } pById)
            {
                projName = pById.Name;
                projPath ??= pById.Location.Directory;
            }
            else if (!string.IsNullOrWhiteSpace(projPath))
            {
                var norm = KanbanTicket.StandardizeStoredPath(projPath);
                var matched = mainWindow.State.Projects.FirstOrDefault(p =>
                    p.Location.ConnectionId == tgt.ConnectionId &&
                    string.Equals(KanbanTicket.StandardizeStoredPath(p.Location.Directory), norm, StringComparison.Ordinal));
                if (matched is not null)
                {
                    projId ??= matched.Id;
                    projName = matched.Name;
                }
                else
                {
                    projName = KanbanTicket.LastPathComponent(projPath);
                }
            }

            var replyText = OptString(args, "reply");
            var d = new KanbanTicketDraft
            {
                Request = requestText,
                Status = status,
                ProjectId = projId,
                ProjectName = projName,
                ProjectPath = projPath,
                Progress = OptString(args, "progress"),
                PrUrl = OptString(args, "pr_url"),
                PrUrls = OptStringList(args, "pr_urls"),
                Branch = OptString(args, "branch"),
                JobId = OptString(args, "job_id"),
                Paused = OptBool(args, "paused") ?? false,
                NeedsAttention = OptBool(args, "needs_attention") ?? false,
                Error = OptString(args, "error"),
                ReviewFeedback = OptString(args, "review_feedback"),
                AddedReply = !string.IsNullOrWhiteSpace(replyText)
                    ? new KanbanReply(Guid.NewGuid(), "user", replyText.Trim(), DateTimeOffset.UtcNow)
                    : null
            };
            return (tgt, d, mainWindow.LocalKanbanStore);
        }).WaitAsync(cancellation);

        KanbanTicket created;
        if (target.IsLocal)
        {
            created = localStore.CreateTicket(draft);
        }
        else
        {
            var res = await RemoteKanbanBridge.Shared.CreateAsync(target, draft, cancellation: cancellation).ConfigureAwait(false);
            created = res.Board.Tickets.LastOrDefault()
                ?? throw new InvalidOperationException("Remote Kanban create returned no ticket.");
        }

        _ = GtkUi.InvokeAsync(() => _ = mainWindow.KanbanView.ReloadBoardAsync(forceRemote: true));
        return SerializeKanbanTicket(created);
    }

    private async Task<object> HandleKanbanUpdateAsync(JsonElement args, CancellationToken cancellation)
    {
        var id = Guid.Parse(args.GetProperty("id").GetString()!);

        var (target, localStore, projects) = await GtkUi.InvokeAsync(() =>
            (KanbanMachineTarget.FromPreferences(mainWindow.State.Preferences, mainWindow.State.Connections),
             mainWindow.LocalKanbanStore,
             mainWindow.State.Projects.ToArray())).WaitAsync(cancellation);

        KanbanTicket? existing;
        if (target.IsLocal)
        {
            existing = localStore.Load().Document.Tickets.FirstOrDefault(t => t.Id == id);
        }
        else
        {
            var remoteSnap = await RemoteKanbanBridge.Shared.LoadAsync(target, cancellation: cancellation).ConfigureAwait(false);
            existing = remoteSnap.Board?.Tickets.FirstOrDefault(t => t.Id == id);
        }

        if (existing is null)
            throw new InvalidOperationException($"Unknown Kanban ticket ID: {id}");

        var changed = new HashSet<string>(StringComparer.Ordinal);
        var nextTitle = args.TryGetProperty("title", out var tEl) && tEl.ValueKind == JsonValueKind.String
            ? tEl.GetString()!.Trim()
            : existing.Title;
        var nextDesc = args.TryGetProperty("description", out var dEl) && dEl.ValueKind == JsonValueKind.String
            ? dEl.GetString()!.Trim()
            : existing.Description;
        var requestText = string.IsNullOrEmpty(nextDesc) ? nextTitle : $"{nextTitle}\n\n{nextDesc}";

        var draft = new KanbanTicketDraft
        {
            Request = requestText,
            Status = existing.Status,
            ProjectId = existing.ProjectId,
            ProjectName = existing.ProjectName,
            ProjectPath = existing.ProjectPath,
            Progress = existing.Progress,
            PrUrl = existing.PrUrl,
            PrUrls = existing.PrUrls.ToList(),
            Branch = existing.Branch,
            JobId = existing.JobId,
            Paused = existing.Paused,
            ResumeRequested = existing.ResumeRequested,
            NeedsAttention = existing.NeedsAttention,
            Error = existing.Error,
            ReviewFeedback = existing.ReviewFeedback,
            ChangedFields = changed
        };

        if (OptString(args, "status") is { } stRaw)
        {
            draft.Status = KanbanStatusExtensions.ParseStatus(stRaw);
            changed.Add("status");
        }

        if (args.TryGetProperty("project_id", out _) || args.TryGetProperty("project_path", out _))
        {
            var projId = OptGuid(args, "project_id");
            var projPath = OptString(args, "project_path");
            string? projName = null;
            if (projId.HasValue && projects.FirstOrDefault(p => p.Id == projId.Value) is { } pById)
            {
                projName = pById.Name;
                projPath ??= pById.Location.Directory;
            }
            else if (!string.IsNullOrWhiteSpace(projPath))
            {
                projName = KanbanTicket.LastPathComponent(projPath);
            }
            draft.ProjectId = projId;
            draft.ProjectName = projName;
            draft.ProjectPath = projPath;
            changed.Add("project");
        }

        if (args.TryGetProperty("progress", out _)) { draft.Progress = OptString(args, "progress"); changed.Add("progress"); }
        if (args.TryGetProperty("pr_url", out _) || args.TryGetProperty("pr_urls", out _))
        {
            if (args.TryGetProperty("pr_url", out _)) draft.PrUrl = OptString(args, "pr_url");
            if (args.TryGetProperty("pr_urls", out _)) draft.PrUrls = OptStringList(args, "pr_urls");
            changed.Add("pr_url");
        }
        if (args.TryGetProperty("branch", out _)) { draft.Branch = OptString(args, "branch"); changed.Add("branch"); }
        if (args.TryGetProperty("job_id", out _)) { draft.JobId = OptString(args, "job_id"); changed.Add("job_id"); }
        if (OptBool(args, "paused") is { } paused) { draft.Paused = paused; changed.Add("paused"); }
        if (OptBool(args, "resume_requested") is { } resReq) { draft.ResumeRequested = resReq; changed.Add("resume_requested"); }
        if (OptBool(args, "needs_attention") is { } att) { draft.NeedsAttention = att; changed.Add("needs_attention"); }
        if (args.TryGetProperty("error", out _)) { draft.Error = OptString(args, "error"); changed.Add("error"); }
        if (args.TryGetProperty("review_feedback", out _)) { draft.ReviewFeedback = OptString(args, "review_feedback"); changed.Add("review_feedback"); }
        if (OptString(args, "reply") is { Length: > 0 } replyText)
        {
            draft.AddedReply = new KanbanReply(Guid.NewGuid(), "user", replyText.Trim(), DateTimeOffset.UtcNow);
            changed.Add("reply");
        }

        KanbanTicket updated;
        if (target.IsLocal)
        {
            updated = localStore.UpdateTicket(id, draft)
                ?? throw new InvalidOperationException($"Unknown Kanban ticket ID: {id}");
        }
        else
        {
            var res = await RemoteKanbanBridge.Shared.UpdateAsync(target, id, draft, existing, cancellation: cancellation).ConfigureAwait(false);
            updated = res.Board.Tickets.FirstOrDefault(t => t.Id == id)
                ?? throw new InvalidOperationException($"Ticket {id} missing after remote update.");
        }

        _ = GtkUi.InvokeAsync(() => _ = mainWindow.KanbanView.ReloadBoardAsync(forceRemote: true));
        return SerializeKanbanTicket(updated);
    }

    private async Task<object> HandleKanbanDeleteAsync(JsonElement args, CancellationToken cancellation)
    {
        var id = Guid.Parse(args.GetProperty("id").GetString()!);
        var (target, localStore) = await GtkUi.InvokeAsync(() =>
            (KanbanMachineTarget.FromPreferences(mainWindow.State.Preferences, mainWindow.State.Connections),
             mainWindow.LocalKanbanStore)).WaitAsync(cancellation);

        bool deleted;
        if (target.IsLocal)
        {
            deleted = localStore.DeleteTicket(id);
        }
        else
        {
            var before = await RemoteKanbanBridge.Shared.LoadAsync(target, cancellation: cancellation).ConfigureAwait(false);
            var had = before.Board?.Tickets.Any(t => t.Id == id) ?? false;
            if (had)
                await RemoteKanbanBridge.Shared.DeleteAsync(target, id, cancellation: cancellation).ConfigureAwait(false);
            deleted = had;
        }

        if (!deleted)
            throw new InvalidOperationException($"Unknown Kanban ticket ID: {id}");

        _ = GtkUi.InvokeAsync(() => _ = mainWindow.KanbanView.ReloadBoardAsync(forceRemote: true));
        return new { deleted = true, id };
    }

    // =========================================================================
    // FULL CONTROL SNAPSHOT BUILDER (100% Wire Parity with Mimpli.Control)
    // =========================================================================

    public object BuildSnapshot()
    {
        var state = mainWindow.State;
        var viewWire = mainWindow.ActiveView switch
        {
            WorkspaceViewKind.Kanban => "kanban",
            WorkspaceViewKind.Factory => "factory",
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
            kanban_file = mainWindow.LocalKanbanStore.FilePath,
            kanban_count = mainWindow.KanbanView.CurrentBoard.Tickets.Count,
            projects_root = state.Preferences.ProjectsRoot,
            selection,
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

    private static object SerializeKanbanTicket(KanbanTicket t) => new
    {
        id = t.Id,
        title = t.Title,
        description = t.Description,
        status = t.Status.ToWireValue(),
        project_id = t.ProjectId,
        project_name = t.ProjectName,
        project_path = t.ProjectPath,
        progress = t.Progress,
        pr_url = t.PrUrl,
        pr_urls = t.EffectivePrUrls,
        branch = t.Branch,
        job_id = t.JobId,
        paused = t.Paused,
        resume_requested = t.ResumeRequested,
        needs_attention = t.NeedsAttention,
        error = t.Error,
        review_feedback = t.ReviewFeedback,
        replies = t.Replies.Select(r => new
        {
            id = r.Id,
            author = r.Author,
            text = r.Text,
            created_at = r.CreatedAt
        }).ToArray(),
        created_at = t.CreatedAt,
        updated_at = t.UpdatedAt
    };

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

    private static string? OptString(JsonElement args, string key) =>
        args.TryGetProperty(key, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;

    private static Guid? OptGuid(JsonElement args, string key) =>
        OptString(args, key) is { Length: > 0 } raw && Guid.TryParse(raw, out var id) ? id : null;

    private static int? OptInt(JsonElement args, string key) =>
        args.TryGetProperty(key, out var v) && v.ValueKind == JsonValueKind.Number && v.TryGetInt32(out var n) ? n : null;

    private static bool? OptBool(JsonElement args, string key) =>
        args.TryGetProperty(key, out var v) && v.ValueKind is JsonValueKind.True or JsonValueKind.False ? v.GetBoolean() : null;

    private static List<string>? OptStringList(JsonElement args, string key) =>
        args.TryGetProperty(key, out var v) && v.ValueKind == JsonValueKind.Array
            ? v.EnumerateArray().Where(e => e.ValueKind == JsonValueKind.String).Select(e => e.GetString()!).ToList()
            : null;
}
