using System.IO;
using System.Text;
using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using Mimpli.Windows.Control;
using Mimpli.Windows.Workspace;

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
            control = new ControlServer(store.DirectoryPath, (request, cancellation) =>
                Dispatcher.InvokeAsync(() => HandleControl(request, cancellation), DispatcherPriority.Background, cancellation).Task.Unwrap());
            if (store.IsPrimary)
            {
                skillInstaller = new SkillInstaller(control);
                _ = skillInstaller.Enroll(ExecutionLocation.Home);
            }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            Report(error.Message);
        }
    }

    private async Task<ControlResponse> HandleControl(ControlRequest request, CancellationToken cancellation)
    {
        if (closing) return ControlResponse.Failure("Mimpli is closing.");
        if (request.PaneId is Guid owner)
        {
            try { return ControlResponse.Success(await BrowserControl(owner, request, cancellation)); }
            catch (Exception error) { return ControlResponse.Failure(error.GetBaseException().Message); }
        }
        try
        {
            ToolSchemas.Validate(ToolSchemas.Control, request.Tool, request.Arguments);
            if (request.Tool == "mimpli_state") return ControlResponse.Success(ControlSnapshot());
            if (request.Tool == "mimpli_terminal_read")
            {
                var paneId = Id(request.Arguments, "pane_id")!.Value;
                FindPane(paneId);
                var terminal = panes.GetValueOrDefault(paneId);
                var max = Number(request.Arguments, "lines", 100);
                return ControlResponse.Success(new { pane_id = paneId, running = terminal?.Running == true, text = terminal?.Text(max) ?? "" });
            }
            if (controlBusy || !IsEnabled) return ControlResponse.Failure("Mimpli is busy. Read its state before retrying.");
            controlBusy = true;
            try
            {
                var result = await ControlAction(request.Tool, request.Arguments, cancellation);
                if (!closing && request.Tool != "mimpli_terminal_send") store.Save(state);
                return ControlResponse.Success(result);
            }
            finally { controlBusy = false; }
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
                var space = new SpaceState { Name = CheckedName(name) };
                state.Spaces.Add(space);
                RenderSidebar();
                return new { id = space.Id, name = space.Name };
            case "mimpli_project_create":
            case "mimpli_project_attach":
                return await ControlProject(args, tool == "mimpli_project_create", cancellation);
            case "mimpli_session_create":
                var projectId = Id(args, "project_id");
                var parentSpace = Id(args, "space_id");
                var parentProject = projectId is Guid projectKey ? FindProject(projectKey) : null;
                if (parentSpace is Guid spaceKey) FindSpace(spaceKey);
                var target = parentProject?.Location ?? ControlTarget(args, false);
                IsolatedWorktree? isolated = null;
                var sessionId = Guid.NewGuid();
                if (Flag(args, "isolated"))
                {
                    if (parentProject is null) throw new InvalidOperationException("Choose a project for a worktree.");
                    var created = await WorktreeService.Create(parentProject, sessionId);
                    target = created.Location;
                    isolated = created.Worktree;
                }
                var createdSession = AddSession(target, parentProject, parentSpace, isolated, sessionId,
                    name is null ? null : CheckedName(name));
                return new { id = createdSession.Id, session_id = createdSession.Id, pane_id = createdSession.ActiveTab.ActivePane.Id,
                    tab_id = createdSession.ActiveTab.Id, path = createdSession.Location.Directory, worktree = createdSession.Worktree };
            case "mimpli_rename":
                var label = CheckedName(name);
                switch (kind)
                {
                    case "space": FindSpace(id).Name = label; break;
                    case "project": FindProject(id).Name = label; break;
                    default: FindSession(id).Name = label; break;
                }
                RenderSidebar();
                if (active is not null) RenderSession();
                return new { id, name = label };
            case "mimpli_select":
                ControlSelect(kind!, id);
                return ControlSnapshot();
            case "mimpli_disclosure":
                var expanded = Flag(args, "expanded");
                if (kind == "space")
                {
                    FindSpace(id).Collapsed = !expanded;
                    if (!expanded)
                        foreach (var project in state.Projects.Where(project => project.SpaceId == id)) project.Collapsed = true;
                }
                else FindProject(id).Collapsed = !expanded;
                RenderSidebar();
                return new { id, expanded };
            case "mimpli_move":
                ControlMove(kind!, id, String(args, "destination_kind")!, Id(args, "destination_id"), Number(args, "index", -1));
                return new { id, moved = true };
            case "mimpli_view":
                var view = String(args, "view");
                if (view == "agents") _ = Dispatcher.InvokeAsync(Agents, DispatcherPriority.Background);
                else if (view == "settings") _ = Dispatcher.InvokeAsync(Settings, DispatcherPriority.Background);
                else if (state.Preferences.HideSidebar) ToggleSidebar();
                return new { view };
            case "mimpli_terminal_send":
                var paneId = Id(args, "pane_id")!.Value;
                var text = String(args, "text")! + (Flag(args, "submit") ? "\r" : "");
                if (panes.GetValueOrDefault(paneId)?.TrySend(text) != true)
                    throw new InvalidOperationException("The terminal is closed or its input queue is full.");
                return new { pane_id = paneId, sent_bytes = Encoding.UTF8.GetByteCount(text) };
            case "mimpli_terminal_split":
                var (session, tab, pane) = FindPane(Id(args, "pane_id")!.Value);
                Split(String(args, "direction") == "down", session, tab, pane);
                Pane(session, tab, tab.ActivePane).Start();
                return new { session_id = session.Id, tab_id = tab.Id, pane_id = tab.ActivePane.Id };
            case "mimpli_terminal_tab_create":
                var targetSession = FindSession(Id(args, "session_id")!.Value);
                AddTerminalTab(targetSession, null);
                Pane(targetSession, targetSession.ActiveTab, targetSession.ActiveTab.ActivePane).Start();
                return new { session_id = targetSession.Id, tab_id = targetSession.ActiveTab.Id, pane_id = targetSession.ActiveTab.ActivePane.Id };
            case "mimpli_tab_move":
                var tabId = Id(args, "tab_id")!.Value;
                var destinationTab = Id(args, "target_tab_id")!.Value;
                var source = FindTab(tabId);
                var destination = FindTab(destinationTab);
                if (source != destination) throw new InvalidOperationException("Both tabs must belong to the same session.");
                var group = DockLayout.Find(DockLayout.Ensure(source), destinationTab)!;
                var edge = Enum.Parse<DropEdge>(String(args, "position")!, ignoreCase: true);
                DockLayout.Move(source, tabId, group, edge, null);
                RedrawSession(source);
                return new { session_id = source.Id, tab_id = tabId };
            case "mimpli_remove":
                await ControlRemove(kind!, id);
                return new { id, removed = true };
            default: throw new InvalidOperationException("Unknown tool.");
        }
    }

    private async Task<object> ControlProject(JsonElement args, bool create, CancellationToken cancellation)
    {
        var target = ControlTarget(args, create);
        var spaceId = Id(args, "space_id");
        if (spaceId is Guid id) FindSpace(id);
        if (!create) target = target with { Directory = String(args, "path")! };
        cancellation.ThrowIfCancellationRequested();
        target = create
            ? await ProjectDirectories.Create(target, CheckedName(String(args, "name")), state.Connections)
            : await ProjectDirectories.Validate(target, state.Connections);
        var comparison = target.Kind == HostKind.Windows ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        var project = state.Projects.FirstOrDefault(value => value.Location.Kind == target.Kind &&
            value.Location.Directory.Equals(target.Directory, comparison) && value.Location.ConnectionId == target.ConnectionId &&
            value.Location.Distribution == target.Distribution);
        if (project is null)
        {
            project = new() { Name = target.Name.Length > 0 ? target.Name : target.Directory, Location = target, SpaceId = spaceId };
            state.Projects.Add(project);
            RenderSidebar();
        }
        return new { id = project.Id, project_id = project.Id, name = project.Name, path = project.Location.Directory,
            distribution = project.Location.Distribution, connection_id = project.Location.ConnectionId };
    }

    private ExecutionLocation ControlTarget(JsonElement args, bool create)
    {
        var distro = String(args, "distribution");
        var remote = Id(args, "connection_id");
        if (distro is not null && remote.HasValue) throw new InvalidOperationException("Choose one machine.");
        if (remote is Guid id)
        {
            var connection = state.Connections.FirstOrDefault(candidate => candidate.Id == id) ??
                throw new InvalidOperationException("Unknown SSH connection.");
            return new(HostKind.Ssh, create ? connection.ProjectsRoot : "~", ConnectionId: connection.Id);
        }
        if (distro is not null) return new(HostKind.Wsl, create ? "~/Projects" : "~", distro);
        return create ? ExecutionLocation.Home with { Directory = state.Preferences.ProjectsRoot } : ExecutionLocation.Home;
    }

    private void ControlMove(string kind, Guid id, string destination, Guid? target, int position)
    {
        if (destination != "root" && target is null || destination == "root" && target.HasValue)
            throw new InvalidOperationException("Choose an exact destination ID or the root.");
        var spaceId = destination == "space" ? FindSpace(target!.Value).Id : (Guid?)null;
        var project = destination == "project" ? FindProject(target!.Value) : null;
        switch (kind)
        {
            case "space" when destination == "root":
                Reorder(state.Spaces, FindSpace(id), _ => true, position);
                break;
            case "project" when project is null:
                var moved = FindProject(id);
                moved.SpaceId = spaceId;
                Reorder(state.Projects, moved, item => item.SpaceId == spaceId, position);
                break;
            case "session":
                var session = FindSession(id);
                session.ProjectId = project?.Id;
                session.SpaceId = project?.SpaceId ?? spaceId;
                Reorder(state.Sessions, session, item => item.SpaceId == session.SpaceId && item.ProjectId == session.ProjectId, position);
                break;
            default: throw new InvalidOperationException("That item cannot be moved there.");
        }
        RenderSidebar();
    }

    private static void Reorder<T>(List<T> values, T item, Func<T, bool> peers, int index)
    {
        values.Remove(item);
        var group = values.Where(peers).ToArray();
        if (index >= 0 && index < group.Length) values.Insert(values.IndexOf(group[index]), item);
        else values.Add(item);
    }

    private void ControlSelect(string kind, Guid id)
    {
        switch (kind)
        {
            case "pane":
                var (session, _, _) = FindPane(id);
                SelectSession(session, paneId: id);
                break;
            case "tab":
                var target = FindTab(id);
                DockLayout.Ensure(target);
                DockLayout.Select(target, id);
                SelectSession(target);
                break;
            case "session": SelectSession(FindSession(id)); break;
            case "space":
                FindSpace(id).Collapsed = false;
                RenderSidebar();
                break;
            case "project":
                FindProject(id).Collapsed = false;
                RenderSidebar();
                break;
        }
    }

    private async Task ControlRemove(string kind, Guid id)
    {
        switch (kind)
        {
            case "space": RemoveSpace(FindSpace(id)); return;
            case "project":
                if (await RemoveProject(FindProject(id), false)) return;
                break;
            case "session":
                if (await RemoveSession(FindSession(id), false)) return;
                break;
            case "pane":
                var (session, tab, pane) = FindPane(id);
                await ClosePane(session, tab, pane);
                if (!tab.Root.Panes().Contains(pane)) return;
                break;
            case "tab":
                var owner = FindTab(id);
                if (owner.Tabs.FirstOrDefault(item => item.Id == id) is { } terminal)
                {
                    await CloseTab(terminal, owner);
                    if (!owner.Tabs.Contains(terminal)) return;
                }
                else { CloseDockTab(owner, id); return; }
                break;
        }
        throw new InvalidOperationException("The item could not be removed. Check whether it is the last terminal or in use.");
    }

    private object ControlSnapshot()
    {
        object Describe(SessionState session)
        {
            var dock = DockLayout.Ensure(session);
            return new
            {
                id = session.Id, name = session.Name, title = session.Conversation ?? session.Name,
                project_id = session.ProjectId, space_id = session.SpaceId, connection_id = session.Location.ConnectionId,
                distribution = session.Location.Distribution, directory = session.Location.Directory,
                open = session.Tabs.SelectMany(tab => tab.Root.Panes()).Any(pane => panes.GetValueOrDefault(pane.Id)?.Running == true),
                selected_tab_id = session.FocusedDockTab,
                tabs = session.Tabs.Select(tab => new
                {
                    id = tab.Id, name = tab.Name, selected_pane_id = tab.SelectedPane,
                    panes = tab.Root.Panes().Select(pane => new
                    {
                        id = pane.Id, tab_id = tab.Id, directory = pane.Directory ?? session.Location.Directory,
                        running = panes.GetValueOrDefault(pane.Id)?.Running == true, agent = panes.GetValueOrDefault(pane.Id)?.Agent
                    })
                }),
                chrome_tabs = session.BrowserTabs.Select(tab => new { id = tab.Id, title = tab.Title, url = tab.Url, owner_pane_id = tab.OwnerPaneId }),
                file_explorer = session.Explorer.Open ? new { id = session.Explorer.Id } : null,
                dock_groups = DockLayout.Leaves(dock).Select(group => new { tabs = group.Tabs, selected_tab_id = group.Selected })
            };
        }
        return new
        {
            app = AppChannel.Title, channel = AppChannel.Current, revision = AppChannel.Revision,
            view = "projects", selection = active?.Id, projects_root = state.Preferences.ProjectsRoot,
            connections = state.Connections.Select(connection => new { id = connection.Id, name = connection.Name, host = connection.Host, port = connection.Port }),
            spaces = state.Spaces.Select(space => new { id = space.Id, name = space.Name, expanded = !space.Collapsed }),
            projects = state.Projects.Select(project => new
            {
                id = project.Id, name = project.Name, path = project.Location.Directory, space_id = project.SpaceId,
                connection_id = project.Location.ConnectionId, distribution = project.Location.Distribution, expanded = !project.Collapsed,
                sessions = state.Sessions.Where(session => session.ProjectId == project.Id).Select(Describe)
            }),
            sessions = state.Sessions.Where(session => session.ProjectId is null).Select(Describe)
        };
    }

    private SpaceState FindSpace(Guid id) => state.Spaces.FirstOrDefault(space => space.Id == id) ?? throw Missing("space");
    private ProjectState FindProject(Guid id) => state.Projects.FirstOrDefault(project => project.Id == id) ?? throw Missing("project");
    private SessionState FindSession(Guid id) => state.Sessions.FirstOrDefault(session => session.Id == id) ?? throw Missing("session");

    private SessionState FindTab(Guid id) => state.Sessions.FirstOrDefault(session => session.Tabs.Any(tab => tab.Id == id) ||
        session.BrowserTabs.Any(tab => tab.Id == id) || session.Explorer.Open && session.Explorer.Id == id) ?? throw Missing("tab");

    private (SessionState Session, TerminalTabState Tab, PaneState Pane) FindPane(Guid id)
    {
        foreach (var session in state.Sessions)
            foreach (var tab in session.Tabs)
                if (tab.Root.Panes().FirstOrDefault(pane => pane.Id == id) is { } pane)
                    return (session, tab, pane);
        throw Missing("pane");
    }

    private static InvalidOperationException Missing(string item) => new($"Unknown {item} ID. Refresh mimpli state.");
    private static string? String(JsonElement args, string key) => args.TryGetProperty(key, out var value) ? value.GetString() : null;
    private static bool Flag(JsonElement args, string key) => args.TryGetProperty(key, out var value) && value.GetBoolean();
    private static int Number(JsonElement args, string key, int fallback) => args.TryGetProperty(key, out var value) ? value.GetInt32() : fallback;
    private static Guid? Id(JsonElement args, string key) => Guid.TryParse(String(args, key), out var value) ? value : null;

    private static string CheckedName(string? name)
    {
        var candidate = name?.Trim() ?? "";
        if (candidate.Length is < 1 or > 120 || candidate.Any(char.IsControl))
            throw new InvalidOperationException("Enter a name from 1 to 120 characters.");
        return candidate;
    }
}
