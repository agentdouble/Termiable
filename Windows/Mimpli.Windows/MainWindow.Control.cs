using System.IO;
using System.Text;
using System.Text.Json;
using System.Windows.Threading;
using Termiable.Core.Agents;
using Termiable.Core.Chatable;
using Termiable.Core.Control;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Kanban;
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

            if (request.Tool == "mimpli_kanban_list")
                return ControlResponse.Success(ControlKanbanList(request.Arguments));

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
                if (!closing && request.Tool is not ("mimpli_terminal_send" or "mimpli_kanban_create" or "mimpli_kanban_update" or "mimpli_kanban_delete"))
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
                    "kanban" => WorkspaceViewKind.Kanban,
                    "factory" => WorkspaceViewKind.Factory,
                    "settings" => WorkspaceViewKind.Settings,
                    _ => WorkspaceViewKind.Projects
                };
                if (targetView == WorkspaceViewKind.Projects && state.Preferences.HideSidebar)
                    ToggleSidebar();
                SwitchView(targetView);
                return new { view };
            }

            case "mimpli_kanban_create":
                return ControlKanbanCreate(args);

            case "mimpli_kanban_update":
                return ControlKanbanUpdate(args);

            case "mimpli_kanban_delete":
                return ControlKanbanDelete(args);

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
    // Kanban Control Tools (mimpli_kanban_list / create / update / delete)
    // -------------------------------------------------------------------------

    private object ControlKanbanList(JsonElement args)
    {
        var doc = kanbanStore.Load().Document;
        cachedLocalKanbanBoard = doc;

        var filterProjectId = Id(args, "project_id");
        var filterProjectPath = KanbanTicket.CleanedOptional(String(args, "project_path"));
        var filterStatusRaw = String(args, "status");
        KanbanStatus? filterStatus = !string.IsNullOrWhiteSpace(filterStatusRaw)
            ? KanbanStatusExtensions.ParseStatus(filterStatusRaw)
            : null;

        ProjectState? matchedProject = filterProjectId is Guid pid
            ? state.Projects.FirstOrDefault(p => p.Id == pid)
            : null;
        var standardizedFilterPath = filterProjectPath is not null
            ? KanbanTicket.StandardizeStoredPath(filterProjectPath)
            : (matchedProject is not null ? KanbanTicket.StandardizeStoredPath(matchedProject.Location.Directory) : null);

        var filtered = doc.Tickets.Where(ticket =>
        {
            if (filterStatus.HasValue && ticket.Status != filterStatus.Value)
                return false;

            if (filterProjectId is Guid targetPid)
            {
                if (ticket.ProjectId == targetPid)
                    return true;
                if (standardizedFilterPath is not null &&
                    !string.IsNullOrWhiteSpace(ticket.ProjectPath) &&
                    string.Equals(KanbanTicket.StandardizeStoredPath(ticket.ProjectPath), standardizedFilterPath, StringComparison.Ordinal))
                {
                    return true;
                }
                if (matchedProject is not null &&
                    string.Equals(ticket.DisplayProjectName, matchedProject.Name, StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
                return false;
            }

            if (standardizedFilterPath is not null)
            {
                return !string.IsNullOrWhiteSpace(ticket.ProjectPath) &&
                       string.Equals(KanbanTicket.StandardizeStoredPath(ticket.ProjectPath), standardizedFilterPath, StringComparison.Ordinal);
            }

            return true;
        }).ToArray();

        return new
        {
            kanban_file = kanbanStore.FilePath,
            count = filtered.Length,
            paused_all = doc.Pause.All,
            paused_projects = doc.Pause.Projects,
            tickets = filtered.Select(SerializeKanbanTicket).ToArray()
        };
    }

    private object ControlKanbanCreate(JsonElement args)
    {
        var title = CheckedName(String(args, "title"));
        var description = String(args, "description")?.Trim() ?? "";
        var requestText = string.IsNullOrEmpty(description) ? title : $"{title}\n\n{description}";

        var statusRaw = String(args, "status");
        var status = !string.IsNullOrWhiteSpace(statusRaw)
            ? KanbanStatusExtensions.ParseStatus(statusRaw)
            : KanbanStatus.Todo;

        var projectId = Id(args, "project_id");
        string? projectName = null;
        var projectPath = KanbanTicket.CleanedOptional(String(args, "project_path"));
        if (projectId is Guid pid)
        {
            var proj = FindProject(pid);
            projectName = proj.Name;
            projectPath ??= proj.Location.Directory;
        }
        else if (projectPath is not null)
        {
            var standardized = KanbanTicket.StandardizeStoredPath(projectPath);
            var matched = state.Projects.FirstOrDefault(p =>
                string.Equals(KanbanTicket.StandardizeStoredPath(p.Location.Directory), standardized, StringComparison.Ordinal));
            if (matched is not null)
            {
                projectId = matched.Id;
                projectName = matched.Name;
            }
            else
            {
                projectName = KanbanTicket.LastPathComponent(projectPath);
            }
        }

        var prUrl = KanbanTicket.CleanedOptional(String(args, "pr_url"));
        var prUrls = ParseStringList(args, "pr_urls");
        var replyText = KanbanTicket.CleanedOptional(String(args, "reply"));

        var draft = new KanbanTicketDraft
        {
            Request = requestText,
            Status = status,
            ProjectId = projectId,
            ProjectName = projectName,
            ProjectPath = projectPath,
            Branch = KanbanTicket.CleanedOptional(String(args, "branch")),
            PrUrl = prUrl,
            PrUrls = prUrls,
            Progress = KanbanTicket.CleanedOptional(String(args, "progress")),
            JobId = KanbanTicket.CleanedOptional(String(args, "job_id")),
            Paused = Flag(args, "paused"),
            NeedsAttention = Flag(args, "needs_attention"),
            Error = KanbanTicket.CleanedOptional(String(args, "error")),
            ReviewFeedback = KanbanTicket.CleanedOptional(String(args, "review_feedback")),
            AddedReply = replyText is not null ? new KanbanReply(text: replyText) : null
        };

        var created = kanbanStore.CreateTicket(draft);
        cachedLocalKanbanBoard = kanbanStore.Load().Document;
        kanbanPanel?.RefreshMachinesAndReload();
        return SerializeKanbanTicket(created);
    }

    private object ControlKanbanUpdate(JsonElement args)
    {
        var ticketId = Id(args, "id")!.Value;
        var currentDoc = kanbanStore.Load().Document;
        var existing = currentDoc.Tickets.FirstOrDefault(t => t.Id == ticketId)
                       ?? throw Missing("kanban ticket");

        var changedFields = new HashSet<string>(StringComparer.Ordinal);
        var nextTitle = args.TryGetProperty("title", out var tEl) && tEl.ValueKind == JsonValueKind.String
            ? CheckedName(tEl.GetString())
            : existing.Title;
        var nextDesc = args.TryGetProperty("description", out var dEl) && dEl.ValueKind == JsonValueKind.String
            ? dEl.GetString()!.Trim()
            : existing.Description;
        var requestText = string.IsNullOrEmpty(nextDesc) ? nextTitle : $"{nextTitle}\n\n{nextDesc}";

        var nextStatus = existing.Status;
        if (args.TryGetProperty("status", out var sEl) && sEl.ValueKind == JsonValueKind.String)
        {
            nextStatus = KanbanStatusExtensions.ParseStatus(sEl.GetString());
            changedFields.Add("status");
        }

        var nextProjectId = existing.ProjectId;
        var nextProjectName = existing.ProjectName;
        var nextProjectPath = existing.ProjectPath;
        if (args.TryGetProperty("project_id", out _) || args.TryGetProperty("project_path", out _))
        {
            changedFields.Add("project");
            var pid = Id(args, "project_id");
            var ppath = KanbanTicket.CleanedOptional(String(args, "project_path"));
            if (pid is Guid explicitPid)
            {
                var proj = FindProject(explicitPid);
                nextProjectId = proj.Id;
                nextProjectName = proj.Name;
                nextProjectPath = ppath ?? proj.Location.Directory;
            }
            else if (ppath is not null)
            {
                var std = KanbanTicket.StandardizeStoredPath(ppath);
                var matched = state.Projects.FirstOrDefault(p =>
                    string.Equals(KanbanTicket.StandardizeStoredPath(p.Location.Directory), std, StringComparison.Ordinal));
                nextProjectId = matched?.Id;
                nextProjectName = matched?.Name ?? KanbanTicket.LastPathComponent(ppath);
                nextProjectPath = ppath;
            }
            else
            {
                nextProjectId = null;
                nextProjectName = null;
                nextProjectPath = null;
            }
        }

        string? nextBranch = existing.Branch;
        if (args.TryGetProperty("branch", out var brEl) && brEl.ValueKind == JsonValueKind.String)
        {
            nextBranch = KanbanTicket.CleanedOptional(brEl.GetString());
            changedFields.Add("branch");
        }

        string? nextPrUrl = existing.PrUrl;
        List<string>? nextPrUrls = null;
        if (args.TryGetProperty("pr_url", out _) || args.TryGetProperty("pr_urls", out _))
        {
            changedFields.Add("pr_url");
            nextPrUrl = KanbanTicket.CleanedOptional(String(args, "pr_url"));
            nextPrUrls = ParseStringList(args, "pr_urls");
        }

        string? nextProgress = existing.Progress;
        if (args.TryGetProperty("progress", out var prgEl) && prgEl.ValueKind == JsonValueKind.String)
        {
            nextProgress = KanbanTicket.CleanedOptional(prgEl.GetString());
            changedFields.Add("progress");
        }

        string? nextJobId = existing.JobId;
        if (args.TryGetProperty("job_id", out var jobEl) && jobEl.ValueKind == JsonValueKind.String)
        {
            nextJobId = KanbanTicket.CleanedOptional(jobEl.GetString());
            changedFields.Add("job_id");
        }

        var nextPaused = existing.Paused;
        if (args.TryGetProperty("paused", out var pauseEl) && pauseEl.ValueKind is JsonValueKind.True or JsonValueKind.False)
        {
            nextPaused = pauseEl.GetBoolean();
            changedFields.Add("paused");
        }

        bool? nextResumeRequested = null;
        var nextNeedsAttention = existing.NeedsAttention;
        var nextError = existing.Error;
        if (args.TryGetProperty("resume_requested", out var resEl) && resEl.ValueKind is JsonValueKind.True or JsonValueKind.False)
        {
            var resumeVal = resEl.GetBoolean();
            nextResumeRequested = resumeVal;
            changedFields.Add("resume_requested");
            if (resumeVal)
            {
                nextPaused = false;
                nextNeedsAttention = false;
                nextError = null;
                changedFields.Add("paused");
                changedFields.Add("needs_attention");
                changedFields.Add("error");
            }
        }

        if (args.TryGetProperty("needs_attention", out var attEl) && attEl.ValueKind is JsonValueKind.True or JsonValueKind.False)
        {
            nextNeedsAttention = attEl.GetBoolean();
            changedFields.Add("needs_attention");
        }

        if (args.TryGetProperty("error", out var errEl) && errEl.ValueKind == JsonValueKind.String)
        {
            nextError = KanbanTicket.CleanedOptional(errEl.GetString());
            changedFields.Add("error");
        }

        string? nextReviewFeedback = null;
        if (args.TryGetProperty("review_feedback", out var rfEl) && rfEl.ValueKind == JsonValueKind.String)
        {
            nextReviewFeedback = rfEl.GetString();
            changedFields.Add("review_feedback");
        }

        var replyText = KanbanTicket.CleanedOptional(String(args, "reply"));

        var draft = new KanbanTicketDraft
        {
            Request = requestText,
            Status = nextStatus,
            ProjectId = nextProjectId,
            ProjectName = nextProjectName,
            ProjectPath = nextProjectPath,
            Branch = nextBranch,
            PrUrl = nextPrUrl,
            PrUrls = nextPrUrls,
            Progress = nextProgress,
            JobId = nextJobId,
            Paused = nextPaused,
            ResumeRequested = nextResumeRequested,
            NeedsAttention = nextNeedsAttention,
            Error = nextError,
            ReviewFeedback = nextReviewFeedback,
            AddedReply = replyText is not null ? new KanbanReply(text: replyText) : null,
            ChangedFields = changedFields
        };

        var updated = kanbanStore.UpdateTicket(ticketId, draft)
                      ?? throw Missing("kanban ticket");
        cachedLocalKanbanBoard = kanbanStore.Load().Document;
        kanbanPanel?.RefreshMachinesAndReload();
        return SerializeKanbanTicket(updated);
    }

    private object ControlKanbanDelete(JsonElement args)
    {
        var ticketId = Id(args, "id")!.Value;
        if (!kanbanStore.DeleteTicket(ticketId))
            throw Missing("kanban ticket");
        cachedLocalKanbanBoard = kanbanStore.Load().Document;
        kanbanPanel?.RefreshMachinesAndReload();
        return new { id = ticketId, deleted = true };
    }

    private static object SerializeKanbanTicket(KanbanTicket ticket) => new
    {
        id = ticket.Id,
        title = ticket.Title,
        description = ticket.Description,
        status = ticket.Status.ToWireValue(),
        project_id = ticket.ProjectId,
        project_name = ticket.DisplayProjectName,
        project_path = ticket.ProjectPath,
        progress = ticket.Progress,
        pr_url = ticket.PrUrl,
        pr_urls = ticket.EffectivePrUrls,
        branch = ticket.Branch,
        job_id = ticket.JobId,
        paused = ticket.Paused,
        resume_requested = ticket.ResumeRequested,
        needs_attention = ticket.NeedsAttention,
        error = ticket.Error,
        review_feedback = ticket.ReviewFeedback,
        replies = ticket.Replies.Select(static r => new
        {
            id = r.Id,
            text = r.Text,
            created_at = r.CreatedAt
        }).ToArray(),
        created_at = ticket.CreatedAt,
        updated_at = ticket.UpdatedAt
    };

    // -------------------------------------------------------------------------
    // Chatable Open Control Tool (mimpli_chatable_open)
    // -------------------------------------------------------------------------

    private object ControlChatableOpen(JsonElement args)
    {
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
        WorkspaceViewKind.Kanban => "kanban",
        WorkspaceViewKind.Factory => "factory",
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
            selection = active?.Id,
            projects_root = state.Preferences.ProjectsRoot,
            kanban_file = kanbanStore.FilePath,
            kanban_count = cachedLocalKanbanBoard.Tickets.Count,
            connections = state.Connections.Select(connection => new
            {
                id = connection.Id,
                name = connection.Name,
                host = connection.Host,
                port = connection.Port,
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

    private static List<string>? ParseStringList(JsonElement args, string key)
    {
        if (!args.TryGetProperty(key, out var el) || el.ValueKind != JsonValueKind.Array)
            return null;
        return el.EnumerateArray()
            .Where(static item => item.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(item.GetString()))
            .Select(static item => item.GetString()!.Trim())
            .ToList();
    }

    private static string CheckedName(string? name)
    {
        var candidate = name?.Trim() ?? "";
        if (candidate.Length is < 1 or > 120 || candidate.Any(char.IsControl))
            throw new InvalidOperationException("Enter a name from 1 to 120 characters.");
        return candidate;
    }
}
