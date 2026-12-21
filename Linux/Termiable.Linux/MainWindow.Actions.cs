using System.Security.Cryptography;
using System.Text;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Kanban;
using Termiable.Core.Workspace;
using Termiable.Linux.Browser;
using Termiable.Linux.Dock;
using Termiable.Linux.Native;
using Termiable.Linux.Terminal;
using Termiable.Linux.Ui;

namespace Termiable.Linux;

internal sealed partial class MainWindow
{
    // =========================================================================
    // BROWSER TOKEN CAPABILITY REGISTRY & LOOKUPS
    // =========================================================================

    public void RegisterBrowserToken(Guid paneId, string? token)
    {
        if (string.IsNullOrWhiteSpace(token))
        {
            browserTokens.TryRemove(paneId, out _);
            return;
        }
        browserTokens[paneId] = Encoding.UTF8.GetBytes(token);
    }

    public bool VerifyBrowserToken(Guid paneId, string? presentedToken)
    {
        if (!state.Preferences.AgentBrowser ||
            string.IsNullOrEmpty(presentedToken) ||
            presentedToken.Length != 64 ||
            !browserTokens.TryGetValue(paneId, out var expectedBytes))
        {
            return false;
        }

        var presentedBytes = Encoding.UTF8.GetBytes(presentedToken);
        return CryptographicOperations.FixedTimeEquals(expectedBytes, presentedBytes);
    }

    private void OnTerminalPaneClosed(Guid paneId)
    {
        browserTokens.TryRemove(paneId, out _);
        foreach (var dock in sessionDocks.Values)
            dock.CloseOwnedBrowserTabs(paneId);
    }

    public (LinuxSessionDock Dock, LinuxTerminalPane Pane)? FindOpenPane(Guid paneId)
    {
        foreach (var dock in sessionDocks.Values)
        {
            if (dock.TerminalPanes.TryGetValue(paneId, out var pane))
                return (dock, pane);
        }
        return null;
    }

    public (LinuxSessionDock Dock, LinuxBrowserPane Browser)? FindOpenBrowserTab(Guid tabId)
    {
        foreach (var dock in sessionDocks.Values)
        {
            if (dock.BrowserPanes.TryGetValue(tabId, out var bp))
                return (dock, bp);
        }
        return null;
    }

    // =========================================================================
    // SESSION DOCK MATERIALIZATION, VIEW & SELECTION SWITCHING
    // =========================================================================

    public LinuxSessionDock EnsureSessionDock(SessionState session)
    {
        if (sessionDocks.TryGetValue(session.Id, out var existing))
            return existing;

        var dock = new LinuxSessionDock(
            session,
            terminalHost,
            browserProfile,
            chatableStore,
            WindowHandle,
            CurrentThemePalette,
            onChanged: () =>
            {
                MarkWorkspaceDirty();
                RebuildSidebarHeaderAndTree();
                RefreshRunningAgentsPanel();
                LinuxNative.tl_gtk_window_set_title(WindowHandle, BuildWindowTitle());
            },
            onRemoteLayoutPublished: () => PublishRemoteSessionLayoutIfSsh(session));

        sessionDocks[session.Id] = dock;
        ParkCanvasWidget(dock.RootWidget);
        return dock;
    }

    public void PublishRemoteSessionLayoutIfSsh(SessionState session)
    {
        if (session.Location.Kind != HostKind.Ssh)
            return;

        var payload = RemoteCatalog.Encode(session);
        var loc = session.Location;
        var conns = state.Connections.ToArray();
        var sid = session.Id;
        _ = Task.Run(async () =>
        {
            try { await RemoteCatalog.Publish(loc, conns, sid, payload).ConfigureAwait(false); }
            catch { /* Best-effort remote catalog sync */ }
        });
    }

    private void EnsureValidInitialSelection()
    {
        if (state.ActiveConnectionId is { } cid && state.Connections.All(c => c.Id != cid))
            state.ActiveConnectionId = null;

        var selected = GetSelectedScopedSession();
        if (selected is not null)
        {
            selectedItemKind = "session";
            selectedItemId = selected.Id;
            return;
        }

        var firstScoped = FirstNonArchivedSessionOnMachine(state.ActiveConnectionId);
        if (firstScoped is not null)
        {
            state.SelectedSession = firstScoped.Id;
            selectedItemKind = "session";
            selectedItemId = firstScoped.Id;
        }
        else
        {
            selectedItemKind = "none";
            selectedItemId = null;
        }
    }

    private SessionState? GetSelectedScopedSession()
    {
        if (state.SelectedSession is not { } sid)
            return null;
        var session = state.Sessions.FirstOrDefault(s => s.Id == sid);
        if (session is null || session.Location.ConnectionId != state.ActiveConnectionId)
            return null;
        if (session.ProjectId is { } pid &&
            state.Projects.FirstOrDefault(p => p.Id == pid) is { IsArchived: true })
        {
            return null;
        }
        return session;
    }

    private SessionState? FirstNonArchivedSessionOnMachine(Guid? connectionId)
    {
        var archivedProjects = state.Projects.Where(p => p.IsArchived).Select(p => p.Id).ToHashSet();
        return state.Sessions.FirstOrDefault(s =>
            s.Location.ConnectionId == connectionId &&
            (!s.ProjectId.HasValue || !archivedProjects.Contains(s.ProjectId.Value)));
    }

    public void SwitchView(WorkspaceViewKind nextView)
    {
        activeView = nextView;
        MountActiveCanvasView(focusTerminal: nextView == WorkspaceViewKind.Projects);
    }

    public void SelectMachine(Guid? connectionId)
    {
        if (connectionId.HasValue && state.Connections.All(c => c.Id != connectionId.Value))
            throw new InvalidOperationException($"Unknown SSH connection ID: {connectionId.Value}");

        state.ActiveConnectionId = connectionId;
        var current = GetSelectedScopedSession();
        if (current is null)
        {
            var fallback = FirstNonArchivedSessionOnMachine(connectionId);
            state.SelectedSession = fallback?.Id;
            if (fallback is not null)
            {
                selectedItemKind = "session";
                selectedItemId = fallback.Id;
            }
            else
            {
                selectedItemKind = connectionId.HasValue ? "machine" : "none";
                selectedItemId = connectionId;
            }
        }

        MarkWorkspaceDirty();
        RebuildSidebarHeaderAndTree();
        if (activeView == WorkspaceViewKind.Projects)
            MountActiveCanvasView(focusTerminal: true);
        else
            RebuildRailMachineButtons();
    }

    public void SelectSpaceInSidebar(Guid spaceId)
    {
        var space = state.Spaces.FirstOrDefault(s => s.Id == spaceId)
            ?? throw new InvalidOperationException($"Unknown space ID: {spaceId}");
        if (state.ActiveConnectionId != space.ConnectionId)
            state.ActiveConnectionId = space.ConnectionId;
        space.Collapsed = false;
        selectedItemKind = "space";
        selectedItemId = space.Id;
        activeView = WorkspaceViewKind.Projects;
        MarkWorkspaceDirty();
        RebuildSidebarHeaderAndTree();
        MountActiveCanvasView(focusTerminal: false);
    }

    public void SelectProjectInSidebar(Guid projectId)
    {
        var project = state.Projects.FirstOrDefault(p => p.Id == projectId)
            ?? throw new InvalidOperationException($"Unknown project ID: {projectId}");
        SelectProjectOrFirstSession(project);
    }

    private void SelectProjectOrFirstSession(ProjectState project)
    {
        if (state.ActiveConnectionId != project.Location.ConnectionId)
            state.ActiveConnectionId = project.Location.ConnectionId;

        project.Collapsed = false;
        activeView = WorkspaceViewKind.Projects;

        var firstSession = state.Sessions.FirstOrDefault(s => s.ProjectId == project.Id);
        if (firstSession is not null)
        {
            SelectSession(firstSession.Id, focus: true);
            return;
        }

        selectedItemKind = "project";
        selectedItemId = project.Id;
        MarkWorkspaceDirty();
        RebuildSidebarHeaderAndTree();
        MountActiveCanvasView(focusTerminal: false);
    }

    public bool SelectSession(Guid sessionId, bool focus = true)
    {
        var session = state.Sessions.FirstOrDefault(s => s.Id == sessionId);
        if (session is null)
            return false;

        if (state.ActiveConnectionId != session.Location.ConnectionId)
            state.ActiveConnectionId = session.Location.ConnectionId;

        if (session.ProjectId is { } pid && state.Projects.FirstOrDefault(p => p.Id == pid) is { } proj)
        {
            proj.Collapsed = false;
            if (proj.SpaceId is { } spId && state.Spaces.FirstOrDefault(s => s.Id == spId) is { } sp)
                sp.Collapsed = false;
        }

        state.SelectedSession = session.Id;
        selectedItemKind = "session";
        selectedItemId = session.Id;
        activeView = WorkspaceViewKind.Projects;

        MarkWorkspaceDirty();
        RebuildSidebarHeaderAndTree();
        MountActiveCanvasView(focusTerminal: focus);
        return true;
    }

    public bool SelectPaneGlobal(Guid paneId, bool focus = true)
    {
        var session = state.Sessions.FirstOrDefault(s =>
            s.Tabs.Any(t => t.Root.Panes().Any(p => p.Id == paneId)));
        if (session is null)
            return false;

        SelectSession(session.Id, focus: false);
        var dock = EnsureSessionDock(session);
        return dock.SelectPane(paneId, focus: focus);
    }

    public bool SelectDockTabGlobal(Guid tabId, bool focus = true)
    {
        var session = state.Sessions.FirstOrDefault(s => DockLayout.ValidTabs(s).Contains(tabId));
        if (session is null)
            return false;

        SelectSession(session.Id, focus: false);
        var dock = EnsureSessionDock(session);
        return dock.SelectDockTab(tabId, focus: focus);
    }

    public void SetDisclosure(string kind, Guid id, bool expanded)
    {
        switch (kind)
        {
            case "machine":
                if (id != Guid.Empty && state.Connections.All(c => c.Id != id))
                    throw new InvalidOperationException($"Unknown machine ID: {id}");
                if (expanded)
                    state.Preferences.CollapsedMachineIds.Remove(id);
                else if (!state.Preferences.CollapsedMachineIds.Contains(id))
                    state.Preferences.CollapsedMachineIds.Add(id);
                break;

            case "space":
            {
                var sp = state.Spaces.FirstOrDefault(s => s.Id == id)
                    ?? throw new InvalidOperationException($"Unknown space ID: {id}");
                sp.Collapsed = !expanded;
                break;
            }

            case "project":
            {
                var pr = state.Projects.FirstOrDefault(p => p.Id == id)
                    ?? throw new InvalidOperationException($"Unknown project ID: {id}");
                pr.Collapsed = !expanded;
                break;
            }

            default:
                throw new InvalidOperationException($"Unsupported disclosure kind: {kind}");
        }

        MarkWorkspaceDirty();
        RebuildSidebarHeaderAndTree();
    }

    // =========================================================================
    // WORKSPACE CREATION, ATTACHMENT, MOVE, RENAME, ARCHIVE & REMOVAL
    // =========================================================================

    public SpaceState CreateSpace(string name, Guid? connectionId)
    {
        var cleaned = name.Trim();
        if (string.IsNullOrEmpty(cleaned))
            throw new InvalidOperationException("Enter a space name.");

        var effectiveConnId = connectionId ?? state.ActiveConnectionId;
        if (effectiveConnId.HasValue && state.Connections.All(c => c.Id != effectiveConnId.Value))
            throw new InvalidOperationException($"Unknown SSH connection ID: {effectiveConnId.Value}");

        var space = new SpaceState
        {
            Name = cleaned,
            ConnectionId = effectiveConnId
        };
        state.Spaces.Add(space);
        selectedItemKind = "space";
        selectedItemId = space.Id;
        MarkWorkspaceDirty();
        RebuildSidebarHeaderAndTree();
        return space;
    }

    public async Task<ProjectState> CreateProjectAsync(string name, Guid? spaceId, Guid? connectionId)
    {
        var cleaned = name.Trim();
        ProjectDirectories.ValidateName(cleaned);

        var (parentLoc, resolvedSpaceId, conns) = await GtkUi.InvokeAsync(() =>
        {
            var effectiveConnId = connectionId;
            if (!effectiveConnId.HasValue && spaceId.HasValue)
                effectiveConnId = state.Spaces.FirstOrDefault(s => s.Id == spaceId.Value)?.ConnectionId;
            effectiveConnId ??= state.ActiveConnectionId;

            if (spaceId.HasValue)
            {
                var sp = state.Spaces.FirstOrDefault(s => s.Id == spaceId.Value)
                    ?? throw new InvalidOperationException($"Unknown space ID: {spaceId.Value}");
                if (sp.ConnectionId != effectiveConnId)
                    throw new InvalidOperationException("Space belongs to a different machine.");
            }

            ExecutionLocation baseLoc;
            if (effectiveConnId is { } cid)
            {
                var conn = state.Connections.FirstOrDefault(c => c.Id == cid)
                    ?? throw new InvalidOperationException($"Unknown SSH connection ID: {cid}");
                var rootDir = string.IsNullOrWhiteSpace(conn.ProjectsRoot) ? "~/Projects" : conn.ProjectsRoot;
                baseLoc = new ExecutionLocation(HostKind.Ssh, rootDir, ConnectionId: cid);
            }
            else
            {
                baseLoc = new ExecutionLocation(HostKind.Local, state.Preferences.ProjectsRoot);
            }

            return (baseLoc, spaceId, state.Connections.ToArray());
        });

        var createdLoc = await ProjectDirectories.Create(parentLoc, cleaned, conns).ConfigureAwait(false);

        return await GtkUi.InvokeAsync(() =>
        {
            var existing = FindMatchingProject(createdLoc);
            if (existing is not null)
            {
                existing.ArchivedAt = null;
                if (resolvedSpaceId.HasValue) existing.SpaceId = resolvedSpaceId;
                EnsureProjectHasOpenSessionAndSelect(existing);
                return existing;
            }

            var proj = new ProjectState
            {
                Name = cleaned,
                Location = createdLoc,
                SpaceId = resolvedSpaceId
            };
            state.Projects.Add(proj);
            EnsureProjectHasOpenSessionAndSelect(proj);
            return proj;
        });
    }

    public async Task<ProjectState> AttachProjectAsync(string path, Guid? spaceId, Guid? connectionId)
    {
        var (candidateLoc, resolvedSpaceId, conns) = await GtkUi.InvokeAsync(() =>
        {
            var effectiveConnId = connectionId;
            if (!effectiveConnId.HasValue && spaceId.HasValue)
                effectiveConnId = state.Spaces.FirstOrDefault(s => s.Id == spaceId.Value)?.ConnectionId;
            effectiveConnId ??= state.ActiveConnectionId;

            if (spaceId.HasValue)
            {
                var sp = state.Spaces.FirstOrDefault(s => s.Id == spaceId.Value)
                    ?? throw new InvalidOperationException($"Unknown space ID: {spaceId.Value}");
                if (sp.ConnectionId != effectiveConnId)
                    throw new InvalidOperationException("Space belongs to a different machine.");
            }

            var loc = effectiveConnId is { } cid
                ? new ExecutionLocation(HostKind.Ssh, path.Trim(), ConnectionId: cid)
                : new ExecutionLocation(HostKind.Local, path.Trim());
            return (loc, spaceId, state.Connections.ToArray());
        });

        var validatedLoc = await ProjectDirectories.Validate(candidateLoc, conns).ConfigureAwait(false);

        return await GtkUi.InvokeAsync(() =>
        {
            // Reattaching an existing project path on the same machine reuses & unarchives it!
            var existing = FindMatchingProject(validatedLoc);
            if (existing is not null)
            {
                existing.ArchivedAt = null;
                if (resolvedSpaceId.HasValue)
                    existing.SpaceId = resolvedSpaceId;
                EnsureProjectHasOpenSessionAndSelect(existing);
                return existing;
            }

            var folderName = validatedLoc.Name;
            var proj = new ProjectState
            {
                Name = string.IsNullOrWhiteSpace(folderName) ? "Project" : folderName,
                Location = validatedLoc,
                SpaceId = resolvedSpaceId
            };
            state.Projects.Add(proj);
            EnsureProjectHasOpenSessionAndSelect(proj);
            if (proj.Location.Kind == HostKind.Ssh)
                _ = RefreshRemoteSessionsAsync(proj);
            return proj;
        });
    }

    private ProjectState? FindMatchingProject(ExecutionLocation location)
    {
        var normTarget = KanbanTicket.StandardizeStoredPath(location.Directory);
        return state.Projects.FirstOrDefault(p =>
            p.Location.Kind == location.Kind &&
            p.Location.ConnectionId == location.ConnectionId &&
            string.Equals(KanbanTicket.StandardizeStoredPath(p.Location.Directory), normTarget, StringComparison.Ordinal));
    }

    private void EnsureProjectHasOpenSessionAndSelect(ProjectState project)
    {
        if (state.ActiveConnectionId != project.Location.ConnectionId)
            state.ActiveConnectionId = project.Location.ConnectionId;

        var session = state.Sessions.FirstOrDefault(s => s.ProjectId == project.Id);
        if (session is null)
        {
            var pane = new PaneState { Directory = project.Location.Directory };
            var tab = new TerminalTabState
            {
                Name = "Terminal 1",
                Root = new PaneNode { Pane = pane },
                SelectedPane = pane.Id
            };
            session = new SessionState
            {
                Name = project.Name,
                ProjectId = project.Id,
                SpaceId = project.SpaceId,
                Location = project.Location,
                RemoteProjectPath = project.Location.Kind == HostKind.Ssh ? project.Location.Directory : null,
                Tabs = [tab],
                SelectedTab = tab.Id
            };
            DockLayout.Ensure(session);
            state.Sessions.Add(session);
            PublishRemoteSessionLayoutIfSsh(session);
        }

        SelectSession(session.Id, focus: true);
    }

    public async Task<(SessionState Session, PaneState Pane, bool DirtyWorktree)> CreateSessionAsync(
        Guid? projectId,
        Guid? spaceId,
        Guid? connectionId,
        string? name,
        bool isolated)
    {
        var prep = await GtkUi.InvokeAsync(() =>
        {
            ProjectState? proj = null;
            SpaceState? space = null;

            if (projectId.HasValue)
            {
                proj = state.Projects.FirstOrDefault(p => p.Id == projectId.Value)
                    ?? throw new InvalidOperationException($"Unknown project ID: {projectId.Value}");
                spaceId ??= proj.SpaceId;
            }
            if (spaceId.HasValue)
            {
                space = state.Spaces.FirstOrDefault(s => s.Id == spaceId.Value)
                    ?? throw new InvalidOperationException($"Unknown space ID: {spaceId.Value}");
            }

            if (isolated && proj is null)
                throw new InvalidOperationException("Isolated Git worktree sessions require a project_id.");

            var effectiveConnId = proj?.Location.ConnectionId ?? space?.ConnectionId ?? connectionId ?? state.ActiveConnectionId;
            ExecutionLocation startLoc;
            if (proj is not null)
            {
                startLoc = proj.Location;
            }
            else if (effectiveConnId is { } cid)
            {
                var conn = state.Connections.FirstOrDefault(c => c.Id == cid)
                    ?? throw new InvalidOperationException($"Unknown SSH connection ID: {cid}");
                startLoc = new ExecutionLocation(HostKind.Ssh, string.IsNullOrWhiteSpace(conn.ProjectsRoot) ? "~" : conn.ProjectsRoot, ConnectionId: cid);
            }
            else
            {
                startLoc = ExecutionLocation.Home;
            }

            return (Project: proj, Space: space, StartLoc: startLoc);
        });

        var sessionId = Guid.NewGuid();
        var finalLoc = prep.StartLoc;
        IsolatedWorktree? worktree = null;
        var dirtySource = false;

        if (isolated && prep.Project is not null)
        {
            var createdWt = await worktrees.Create(prep.Project, sessionId).ConfigureAwait(false);
            finalLoc = createdWt.Location;
            worktree = createdWt.Worktree;
            dirtySource = createdWt.Dirty;
        }

        return await GtkUi.InvokeAsync(() =>
        {
            var existingCount = prep.Project is not null
                ? state.Sessions.Count(s => s.ProjectId == prep.Project.Id)
                : state.Sessions.Count(s => s.ProjectId is null && s.Location.ConnectionId == finalLoc.ConnectionId);

            var defaultName = prep.Project is not null
                ? (isolated ? $"Worktree {existingCount + 1}" : $"Session {existingCount + 1}")
                : $"Terminal {existingCount + 1}";

            var pane = new PaneState { Directory = finalLoc.Directory };
            var tab = new TerminalTabState
            {
                Name = "Terminal 1",
                Root = new PaneNode { Pane = pane },
                SelectedPane = pane.Id
            };

            var session = new SessionState
            {
                Id = sessionId,
                Name = !string.IsNullOrWhiteSpace(name) ? name.Trim() : defaultName,
                ProjectId = prep.Project?.Id,
                SpaceId = prep.Space?.Id ?? prep.Project?.SpaceId,
                Location = finalLoc,
                RemoteProjectPath = prep.Project?.Location.Kind == HostKind.Ssh ? prep.Project.Location.Directory : null,
                Worktree = worktree,
                Tabs = [tab],
                SelectedTab = tab.Id
            };
            DockLayout.Ensure(session);
            state.Sessions.Add(session);
            PublishRemoteSessionLayoutIfSsh(session);
            SelectSession(session.Id, focus: true);
            return (session, pane, dirtySource);
        });
    }

    public object RenameItem(string kind, Guid id, string newName)
    {
        var cleaned = newName.Trim();
        if (string.IsNullOrEmpty(cleaned))
            throw new InvalidOperationException("Name cannot be empty.");

        switch (kind)
        {
            case "space":
            {
                var sp = state.Spaces.FirstOrDefault(s => s.Id == id)
                    ?? throw new InvalidOperationException($"Unknown space ID: {id}");
                sp.Name = cleaned;
                break;
            }
            case "project":
            {
                var pr = state.Projects.FirstOrDefault(p => p.Id == id)
                    ?? throw new InvalidOperationException($"Unknown project ID: {id}");
                pr.Name = cleaned;
                break;
            }
            case "session":
            {
                var se = state.Sessions.FirstOrDefault(s => s.Id == id)
                    ?? throw new InvalidOperationException($"Unknown session ID: {id}");
                se.Name = cleaned;
                PublishRemoteSessionLayoutIfSsh(se);
                break;
            }
            default:
                throw new InvalidOperationException($"Unsupported rename kind: {kind}");
        }

        MarkWorkspaceDirty();
        RebuildSidebarHeaderAndTree();
        LinuxNative.tl_gtk_window_set_title(WindowHandle, BuildWindowTitle());
        return new { kind, id, name = cleaned };
    }

    public object MoveItem(string kind, Guid id, string destinationKind, Guid? destinationId, int? index)
    {
        switch (kind)
        {
            case "space":
            {
                var space = state.Spaces.FirstOrDefault(s => s.Id == id)
                    ?? throw new InvalidOperationException($"Unknown space ID: {id}");
                if (destinationKind == "machine" && destinationId.HasValue)
                    space.ConnectionId = destinationId.Value == Guid.Empty ? null : destinationId.Value;

                ReorderInList(state.Spaces, space, s => s.ConnectionId == space.ConnectionId, index);
                break;
            }

            case "project":
            {
                var proj = state.Projects.FirstOrDefault(p => p.Id == id)
                    ?? throw new InvalidOperationException($"Unknown project ID: {id}");
                if (destinationKind == "space")
                {
                    var dstSpace = state.Spaces.FirstOrDefault(s => s.Id == destinationId)
                        ?? throw new InvalidOperationException("Select a valid destination space.");
                    if (dstSpace.ConnectionId != proj.Location.ConnectionId)
                        throw new InvalidOperationException("Project cannot move to a space on another machine.");
                    proj.SpaceId = dstSpace.Id;
                }
                else if (destinationKind is "root" or "machine")
                {
                    proj.SpaceId = null;
                }
                else
                {
                    throw new InvalidOperationException($"Projects cannot move into {destinationKind}.");
                }

                foreach (var s in state.Sessions.Where(s => s.ProjectId == proj.Id))
                    s.SpaceId = proj.SpaceId;

                ReorderInList(
                    state.Projects,
                    proj,
                    p => !p.IsArchived && p.Location.ConnectionId == proj.Location.ConnectionId && p.SpaceId == proj.SpaceId,
                    index);
                break;
            }

            case "session":
            {
                var sess = state.Sessions.FirstOrDefault(s => s.Id == id)
                    ?? throw new InvalidOperationException($"Unknown session ID: {id}");
                if (destinationKind == "project")
                {
                    var dstProj = state.Projects.FirstOrDefault(p => p.Id == destinationId)
                        ?? throw new InvalidOperationException("Select a valid destination project.");
                    if (dstProj.Location.ConnectionId != sess.Location.ConnectionId)
                        throw new InvalidOperationException("Session cannot move across machines.");
                    sess.ProjectId = dstProj.Id;
                    sess.SpaceId = dstProj.SpaceId;
                }
                else if (destinationKind == "space")
                {
                    var dstSpace = state.Spaces.FirstOrDefault(s => s.Id == destinationId)
                        ?? throw new InvalidOperationException("Select a valid destination space.");
                    if (dstSpace.ConnectionId != sess.Location.ConnectionId)
                        throw new InvalidOperationException("Session cannot move across machines.");
                    sess.ProjectId = null;
                    sess.SpaceId = dstSpace.Id;
                }
                else if (destinationKind is "root" or "machine")
                {
                    sess.ProjectId = null;
                    sess.SpaceId = null;
                }

                ReorderInList(
                    state.Sessions,
                    sess,
                    s => s.Location.ConnectionId == sess.Location.ConnectionId &&
                         s.ProjectId == sess.ProjectId &&
                         s.SpaceId == sess.SpaceId,
                    index);
                break;
            }

            default:
                throw new InvalidOperationException($"Unsupported move kind: {kind}");
        }

        MarkWorkspaceDirty();
        RebuildSidebarHeaderAndTree();
        return new { moved = true, kind, id, destination_kind = destinationKind, destination_id = destinationId };
    }

    private static void ReorderInList<T>(List<T> list, T item, Func<T, bool> peerPredicate, int? targetIndex) where T : class
    {
        if (!targetIndex.HasValue)
            return;

        list.Remove(item);
        var peerIndices = new List<int>();
        for (var i = 0; i < list.Count; i++)
        {
            if (peerPredicate(list[i]))
                peerIndices.Add(i);
        }

        if (peerIndices.Count == 0 || targetIndex.Value < 0 || targetIndex.Value >= peerIndices.Count)
        {
            var insertPos = peerIndices.Count > 0 ? peerIndices[^1] + 1 : list.Count;
            list.Insert(insertPos, item);
        }
        else
        {
            list.Insert(peerIndices[targetIndex.Value], item);
        }
    }

    public void SetArchiveProject(ProjectState project, bool archived)
    {
        project.ArchivedAt = archived ? DateTimeOffset.UtcNow : null;
        if (archived)
        {
            // Dispose any open session docks for the archived project and reselect next active session
            foreach (var sess in state.Sessions.Where(s => s.ProjectId == project.Id).ToArray())
            {
                if (sessionDocks.Remove(sess.Id, out var dock))
                {
                    UnregisterCanvasWidget(dock.RootWidget);
                    dock.Dispose();
                }
            }
            if (GetSelectedScopedSession() is null)
                state.SelectedSession = FirstNonArchivedSessionOnMachine(state.ActiveConnectionId)?.Id;
        }
        else
        {
            activeView = WorkspaceViewKind.Projects;
            SelectProjectOrFirstSession(project);
            return;
        }

        MarkWorkspaceDirty();
        RebuildSidebarHeaderAndTree();
        RefreshRunningAgentsPanel(forceRebuild: true);
        MountActiveCanvasView();
    }

    public async Task<object> RemoveItemAsync(string kind, Guid id)
    {
        switch (kind)
        {
            case "space":
            {
                return await GtkUi.InvokeAsync(() =>
                {
                    var sp = state.Spaces.FirstOrDefault(s => s.Id == id)
                        ?? throw new InvalidOperationException($"Unknown space ID: {id}");
                    foreach (var p in state.Projects.Where(p => p.SpaceId == sp.Id))
                        p.SpaceId = null;
                    foreach (var s in state.Sessions.Where(s => s.SpaceId == sp.Id))
                        s.SpaceId = null;
                    state.Spaces.Remove(sp);
                    MarkWorkspaceDirty();
                    RebuildSidebarHeaderAndTree();
                    return (object)new { removed = true, kind, id };
                });
            }

            case "pane":
            {
                return await GtkUi.InvokeAsync(() =>
                {
                    var ownerSession = state.Sessions.FirstOrDefault(s =>
                        s.Tabs.Any(t => t.Root.Panes().Any(p => p.Id == id)))
                        ?? throw new InvalidOperationException($"Unknown pane ID: {id}");
                    var dock = EnsureSessionDock(ownerSession);
                    if (!dock.RemoveTerminalPane(id))
                        throw new InvalidOperationException("Cannot close the last terminal pane in a session; remove the session instead.");
                    return (object)new { removed = true, kind, id };
                });
            }

            case "tab":
            {
                return await GtkUi.InvokeAsync(() =>
                {
                    var ownerSession = state.Sessions.FirstOrDefault(s => DockLayout.ValidTabs(s).Contains(id))
                        ?? throw new InvalidOperationException($"Unknown tab ID: {id}");
                    var dock = EnsureSessionDock(ownerSession);
                    if (!dock.CloseDockTabImmediate(id))
                        throw new InvalidOperationException("Cannot close the last terminal tab in a session; remove the session instead.");
                    return (object)new { removed = true, kind, id };
                });
            }

            case "session":
            {
                var session = await GtkUi.InvokeAsync(() =>
                    state.Sessions.FirstOrDefault(s => s.Id == id)
                    ?? throw new InvalidOperationException($"Unknown session ID: {id}"));
                await TearDownAndRemoveSessionsAsync([session]).ConfigureAwait(false);
                return new { removed = true, kind, id };
            }

            case "project":
            {
                var (project, projSessions) = await GtkUi.InvokeAsync(() =>
                {
                    var proj = state.Projects.FirstOrDefault(p => p.Id == id)
                        ?? throw new InvalidOperationException($"Unknown project ID: {id}");
                    var sessions = state.Sessions.Where(s => s.ProjectId == proj.Id).ToArray();
                    return (proj, sessions);
                });

                await TearDownAndRemoveSessionsAsync(projSessions).ConfigureAwait(false);

                await GtkUi.InvokeAsync(() =>
                {
                    state.Projects.Remove(project);
                    if (selectedItemKind == "project" && selectedItemId == project.Id)
                    {
                        selectedItemKind = "none";
                        selectedItemId = null;
                    }
                    MarkWorkspaceDirty();
                    RebuildSidebarHeaderAndTree();
                    MountActiveCanvasView();
                });
                return new { removed = true, kind, id };
            }

            default:
                throw new InvalidOperationException($"Unsupported remove kind: {kind}");
        }
    }

    private async Task TearDownAndRemoveSessionsAsync(IReadOnlyList<SessionState> sessionsToRemove)
    {
        if (sessionsToRemove.Count == 0)
            return;

        // 1. Capture metadata & dispose UI docks on GTK main thread
        var cleanupItems = await GtkUi.InvokeAsync(() =>
        {
            var list = new List<(SessionState Session, string ProjectName, Guid[] PaneIds, IReadOnlyList<SshConnection> Conns)>();
            var connsSnap = state.Connections.ToArray();

            foreach (var sess in sessionsToRemove)
            {
                var projName = sess.ProjectId is { } pid
                    ? state.Projects.FirstOrDefault(p => p.Id == pid)?.Name ?? sess.Name
                    : sess.Name;
                var paneIds = sess.Tabs.SelectMany(t => t.Root.Panes()).Select(p => p.Id).ToArray();

                if (sessionDocks.Remove(sess.Id, out var dock))
                {
                    UnregisterCanvasWidget(dock.RootWidget);
                    dock.Dispose();
                }

                state.Sessions.Remove(sess);
                list.Add((sess, projName, paneIds, connsSnap));
            }

            if (GetSelectedScopedSession() is null)
            {
                var next = FirstNonArchivedSessionOnMachine(state.ActiveConnectionId);
                state.SelectedSession = next?.Id;
                selectedItemKind = next is not null ? "session" : "none";
                selectedItemId = next?.Id;
            }

            MarkWorkspaceDirty();
            RebuildSidebarHeaderAndTree();
            RefreshRunningAgentsPanel(forceRebuild: true);
            MountActiveCanvasView();
            return list;
        });

        // 2. Archive isolated Git worktrees + terminate SSH tmux panes & remote catalog entries
        foreach (var (sess, projName, paneIds, conns) in cleanupItems)
        {
            if (sess.Location.Kind == HostKind.Ssh)
            {
                try { await SshSessions.Close(sess.Location, conns, paneIds).ConfigureAwait(false); } catch { }
                try { await RemoteCatalog.Remove(sess.Location, conns, sess.Id).ConfigureAwait(false); } catch { }
            }

            if (sess.Worktree is not null)
            {
                try
                {
                    var plan = await worktrees.ArchivePlan(sess, projName).ConfigureAwait(false);
                    var moved = await worktrees.Move(plan).ConfigureAwait(false);
                    await GtkUi.InvokeAsync(() =>
                    {
                        state.Archives.RemoveAll(a => a.Id == moved.Id);
                        state.Archives.Add(moved);
                        MarkWorkspaceDirty();
                    });
                }
                catch (Exception ex)
                {
                    Console.Error.WriteLine($"[Termiable] Worktree archive warning: {ex.Message}");
                }
            }
        }
    }

    public async Task RefreshRemoteSessionsAsync(ProjectState project)
    {
        if (project.Location.Kind != HostKind.Ssh)
            return;

        try
        {
            var conns = await GtkUi.InvokeAsync(() => state.Connections.ToArray());
            var discovered = await RemoteCatalog.Discover(project, conns).ConfigureAwait(false);

            await GtkUi.InvokeAsync(() =>
            {
                var existingIds = state.Sessions.Select(s => s.Id).ToHashSet();
                var added = 0;
                foreach (var remoteSess in discovered)
                {
                    if (existingIds.Add(remoteSess.Id))
                    {
                        DockLayout.Ensure(remoteSess);
                        state.Sessions.Add(remoteSess);
                        added++;
                    }
                }
                if (added > 0)
                {
                    project.Collapsed = false;
                    MarkWorkspaceDirty();
                    RebuildSidebarHeaderAndTree();
                }
            });
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(WindowHandle, $"Remote Sessions · {project.Name}", ex.Message);
        }
    }

    // =========================================================================
    // INTERACTIVE DIALOG HELPERS (Create Space / Project / Folder / Color)
    // =========================================================================

    private async Task PromptCreateSpaceAsync()
    {
        var name = await GtkDialogs.PromptTextAsync(
            WindowHandle,
            "New Space",
            $"Space name on {ActiveMachineDisplayName()}:",
            placeholder: "Backend",
            confirmLabel: "Create Space");
        if (string.IsNullOrWhiteSpace(name))
            return;

        try
        {
            CreateSpace(name, state.ActiveConnectionId);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(WindowHandle, "Create Space", ex.Message);
        }
    }

    private async Task PromptCreateProjectAsync(Guid? spaceId)
    {
        var name = await GtkDialogs.PromptTextAsync(
            WindowHandle,
            "New Project",
            $"Create new project folder on {ActiveMachineDisplayName()}:",
            placeholder: "my-project",
            confirmLabel: "Create Project");
        if (string.IsNullOrWhiteSpace(name))
            return;

        try
        {
            await CreateProjectAsync(name, spaceId, state.ActiveConnectionId);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(WindowHandle, "Create Project Failed", ex.Message);
        }
    }

    private async Task PromptAttachFolderAsync(Guid? spaceId)
    {
        ExecutionLocation startLoc;
        if (state.ActiveConnectionId is { } cid && state.Connections.FirstOrDefault(c => c.Id == cid) is { } conn)
            startLoc = new ExecutionLocation(HostKind.Ssh, string.IsNullOrWhiteSpace(conn.ProjectsRoot) ? "~" : conn.ProjectsRoot, ConnectionId: cid);
        else
            startLoc = new ExecutionLocation(HostKind.Local, state.Preferences.ProjectsRoot);

        var chosen = await GtkDialogs.PickFolderAsync(
            WindowHandle,
            $"Attach Existing Folder ({ActiveMachineDisplayName()})",
            startLoc,
            state.Connections);
        if (string.IsNullOrWhiteSpace(chosen))
            return;

        try
        {
            await AttachProjectAsync(chosen, spaceId, state.ActiveConnectionId);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(WindowHandle, "Attach Folder Failed", ex.Message);
        }
    }

    public async Task CreateProjectFromFolderInteractiveAsync(string folderPath)
    {
        if (string.IsNullOrWhiteSpace(folderPath))
            return;

        try
        {
            await AttachProjectAsync(folderPath, spaceId: null, connectionId: state.ActiveConnectionId);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(WindowHandle, "Create Project from Folder", ex.Message);
        }
    }

    private async Task CreateAndSelectSessionInteractiveAsync(Guid? projectId, Guid? spaceId, bool isolated)
    {
        try
        {
            var (_, _, dirty) = await CreateSessionAsync(projectId, spaceId, state.ActiveConnectionId, name: null, isolated: isolated);
            if (isolated && dirty)
            {
                GtkDialogs.ShowInfo(
                    WindowHandle,
                    "Isolated Worktree Created",
                    "Note: The source repository has uncommitted changes. The new isolated worktree was created cleanly from HEAD.");
            }
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(WindowHandle, isolated ? "Worktree Creation Failed" : "Session Creation Failed", ex.Message);
        }
    }

    private async Task PromptRenameInteractiveAsync(string kind, Guid id, string currentName)
    {
        var edited = await GtkDialogs.PromptTextAsync(
            WindowHandle,
            $"Rename {kind}",
            "New display name:",
            initialText: currentName,
            confirmLabel: "Rename");
        if (string.IsNullOrWhiteSpace(edited) || edited.Trim() == currentName)
            return;

        try
        {
            RenameItem(kind, id, edited);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(WindowHandle, "Rename Failed", ex.Message);
        }
    }

    private async Task RemoveProjectInteractiveAsync(ProjectState project)
    {
        var ok = await GtkDialogs.ConfirmAsync(
            WindowHandle,
            "Remove Project from Termiable",
            $"Remove '{project.Name}' from Termiable and close its active terminals?\n\nProject files at {project.Location.Directory} are kept intact on disk.",
            confirmLabel: "Remove Project",
            destructive: true);
        if (!ok) return;

        try
        {
            await RemoveItemAsync("project", project.Id);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(WindowHandle, "Remove Project Failed", ex.Message);
        }
    }

    private async Task RemoveSessionInteractiveAsync(SessionState session)
    {
        var msg = session.Worktree is { } wt
            ? $"Close worktree session '{session.Name}' ({wt.Branch})?\n\nThe Git worktree will be archived safely under Settings → Personalization."
            : $"Close terminal session '{session.Name}' and terminate its shells?";

        var ok = await GtkDialogs.ConfirmAsync(WindowHandle, "Close Session", msg, "Close Session", destructive: true);
        if (!ok) return;

        try
        {
            await RemoveItemAsync("session", session.Id);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(WindowHandle, "Close Session Failed", ex.Message);
        }
    }

    // -------------------------------------------------------------------------
    // 10 KanbanProjectColor + Automatic Picker Modal ("Couleur des cartes…")
    // -------------------------------------------------------------------------

    private void ShowProjectColorModal(ProjectState project)
    {
        nint dlg = 0;
        var onClose = GtkUi.Pin<LinuxNative.BoolCb>(_ =>
        {
            if (dlg != 0) LinuxNative.tl_gtk_window_destroy(dlg);
            dlg = 0;
            return 1;
        });
        dlg = LinuxNative.tl_gtk_dialog_new(WindowHandle, $"Couleur des cartes · {project.Name}", 400, 460, 1, onClose, 0);

        var root = GtkUi.Box(vertical: true, spacing: 8, cssClass: "tl-window");
        LinuxNative.tl_gtk_widget_set_margins(root, 16, 16, 16, 16);
        LinuxNative.tl_gtk_box_append(root, GtkUi.Label($"Choisir la couleur des cartes Kanban pour {project.Name} :", cssClass: "tl-bold", wrap: true));

        void PickColor(KanbanProjectColor? chosen)
        {
            if (dlg != 0)
            {
                LinuxNative.tl_gtk_window_destroy(dlg);
                dlg = 0;
            }
            _ = ApplyProjectKanbanColorAsync(project, chosen);
        }

        LinuxNative.tl_gtk_box_append(root, GtkUi.Button("Automatique (Palette équilibrée)", () => PickColor(null)));

        var gridList = GtkUi.Box(vertical: true, spacing: 6);
        foreach (var theme in KanbanProjectColorExtensions.AllThemes)
        {
            var capturedColor = theme.Color;
            var slug = theme.Name;
            var cardBtn = GtkUi.Button(
                $"●  {theme.DisplayName} ({slug})",
                () => PickColor(capturedColor),
                cssClass: $"tl-kcard-{slug}");
            LinuxNative.tl_gtk_box_append(gridList, cardBtn);
        }

        LinuxNative.tl_gtk_box_append(root, GtkUi.Scrolled(gridList, hPolicy: 1, vPolicy: 0, hexpand: true, vexpand: true));
        LinuxNative.tl_gtk_box_append(root, GtkUi.Button("Fermer", () =>
        {
            if (dlg != 0) LinuxNative.tl_gtk_window_destroy(dlg);
            dlg = 0;
        }));

        LinuxNative.tl_gtk_window_set_child(dlg, root);
        LinuxNative.tl_gtk_window_present(dlg);
    }

    private async Task ApplyProjectKanbanColorAsync(ProjectState project, KanbanProjectColor? color)
    {
        var storageKey = KanbanTicket.StandardizeStoredPath(project.Location.Directory);
        var removeAliases = new[]
        {
            $"id:{project.Id:D}".ToLowerInvariant(),
            $"name:{project.Name.Trim().ToLowerInvariant()}"
        };

        try
        {
            if (project.Location.Kind == HostKind.Local)
            {
                localKanbanStore.SetProjectColor(storageKey, color, removeAliases);
            }
            else if (project.Location.ConnectionId is { } cid &&
                     state.Connections.FirstOrDefault(c => c.Id == cid) is { } conn)
            {
                var target = KanbanMachineTarget.ForSsh(conn);
                await RemoteKanbanBridge.Shared.SetProjectColorAsync(target, storageKey, color, removeAliases).ConfigureAwait(false);
            }

            await kanbanView.ReloadBoardAsync(forceRemote: true).ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            GtkDialogs.ShowInfo(WindowHandle, "Couleur des cartes", ex.Message);
        }
    }
}
