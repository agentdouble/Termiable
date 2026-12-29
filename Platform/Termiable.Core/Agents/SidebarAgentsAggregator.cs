using Termiable.Core.Workspace;

namespace Termiable.Core.Agents;

public enum SidebarAgentGroupKind
{
    Waiting = 0,
    Working = 1,
    Idle = 2
}

public static class SidebarAgentGroupKindExtensions
{
    public static string ToTitle(this SidebarAgentGroupKind group) => group switch
    {
        SidebarAgentGroupKind.Waiting => "En attente",
        SidebarAgentGroupKind.Working => "En cours",
        _ => "Inactifs"
    };

    public static SidebarAgentGroupKind GroupFor(AgentProgramState state) =>
        state.IsWaiting()
            ? SidebarAgentGroupKind.Waiting
            : state == AgentProgramState.Working
                ? SidebarAgentGroupKind.Working
                : SidebarAgentGroupKind.Idle;
}

public sealed record SidebarAgentGroupSection(
    SidebarAgentGroupKind Group,
    string Title,
    IReadOnlyList<LiveAgentEntry> Entries);

public sealed record LivePaneAgentInfo(
    Guid PaneId,
    SessionAgentKind Agent,
    AgentProgramState State,
    string? ConversationTitle,
    DateTimeOffset ActivitySince,
    bool NeedsApproval = false);

public sealed record LiveChatableAgentInfo(
    Guid TabId,
    SessionAgentKind? Agent,
    AgentProgramState State,
    string? ConversationTitle,
    DateTimeOffset ActivitySince);

public static class SidebarAgentsAggregator
{
    public const int MaxShortcutCount = 9;

    public static IReadOnlyList<LiveAgentEntry> BuildEntries(
        WorkspaceState workspace,
        IReadOnlyDictionary<Guid, LivePaneAgentInfo>? livePanes = null,
        IReadOnlyDictionary<Guid, LiveChatableAgentInfo>? liveChatableTabs = null,
        DateTimeOffset? defaultActivityTimestamp = null,
        IReadOnlyList<LiveAgentEntry>? ctoWorkers = null)
    {
        ArgumentNullException.ThrowIfNull(workspace);

        var fallbackTime = defaultActivityTimestamp ?? DateTimeOffset.UtcNow;
        var projectsById = workspace.Projects.ToDictionary(p => p.Id);
        var orderedSessions = OrderSessionsForSidebar(workspace, projectsById);
        var entries = new List<LiveAgentEntry>();

        foreach (var session in orderedSessions)
        {
            ProjectState? project = null;
            if (session.ProjectId is Guid pid && projectsById.TryGetValue(pid, out project) && project.IsArchived)
                continue;

            var projectName = project?.Name ?? session.Location.Label(workspace.Connections);

            if (livePanes is not null && livePanes.Count > 0)
            {
                foreach (var tab in session.Tabs)
                {
                    foreach (var pane in tab.Root.Panes())
                    {
                        if (!livePanes.TryGetValue(pane.Id, out var paneInfo))
                            continue;

                        var browserNeedsApproval = session.BrowserTabs.Any(
                            browserTab => browserTab.OwnerPaneId == pane.Id && browserTab.NeedsApproval);
                        var effectiveState = (paneInfo.NeedsApproval || browserNeedsApproval)
                            ? AgentProgramState.Approval
                            : paneInfo.State;

                        var title = FirstNonEmpty(paneInfo.ConversationTitle, session.Conversation, session.Name);
                        entries.Add(new LiveAgentEntry(
                            Key: $"pane:{pane.Id:D}",
                            Agent: paneInfo.Agent,
                            State: effectiveState,
                            SessionId: session.Id,
                            PaneId: pane.Id,
                            ChatableTabId: null,
                            ProjectId: project?.Id,
                            ProjectName: projectName,
                            ConversationTitle: title,
                            ConnectionId: session.Location.ConnectionId,
                            Distribution: session.Location.Distribution,
                            ActivitySince: paneInfo.ActivitySince,
                            IsChatable: false));
                    }
                }
            }

            foreach (var chatTab in session.ChatableTabs)
            {
                LiveChatableAgentInfo? chatInfo = null;
                liveChatableTabs?.TryGetValue(chatTab.Id, out chatInfo);

                var agent = chatInfo?.Agent
                    ?? SessionAgentKindExtensions.ParseOrNull(chatTab.Agent)
                    ?? SessionAgentKind.Agy;
                var state = chatInfo?.State ?? AgentProgramState.Idle;
                var activitySince = chatInfo?.ActivitySince ?? fallbackTime;
                var title = FirstNonEmpty(chatInfo?.ConversationTitle, chatTab.Title, $"{agent.ToDisplayName()} Chat");

                entries.Add(new LiveAgentEntry(
                    Key: $"chatable:{chatTab.Id:D}",
                    Agent: agent,
                    State: state,
                    SessionId: session.Id,
                    PaneId: null,
                    ChatableTabId: chatTab.Id,
                    ProjectId: project?.Id,
                    ProjectName: projectName,
                    ConversationTitle: title,
                    ConnectionId: session.Location.ConnectionId,
                    Distribution: session.Location.Distribution,
                    ActivitySince: activitySince,
                    IsChatable: true));
            }
        }

        if (ctoWorkers is { Count: > 0 })
        {
            var seen = new HashSet<string>(entries.Select(e => e.Key), StringComparer.Ordinal);
            foreach (var worker in ctoWorkers)
            {
                if (seen.Add(worker.Key))
                    entries.Add(worker);
            }
        }

        return entries;
    }

    public static IReadOnlyList<SidebarAgentGroupSection> GroupByState(IEnumerable<LiveAgentEntry> entries)
    {
        ArgumentNullException.ThrowIfNull(entries);
        var materialized = entries as IReadOnlyList<LiveAgentEntry> ?? entries.ToArray();
        if (materialized.Count == 0)
            return [];

        var sections = new List<SidebarAgentGroupSection>(3);
        foreach (var group in new[] { SidebarAgentGroupKind.Waiting, SidebarAgentGroupKind.Working, SidebarAgentGroupKind.Idle })
        {
            var matching = materialized
                .Where(entry => SidebarAgentGroupKindExtensions.GroupFor(entry.State) == group)
                .OrderBy(entry => entry.State.SortPriority())
                .ThenByDescending(entry => entry.ActivitySince)
                .ThenBy(entry => entry.ConversationTitle, StringComparer.OrdinalIgnoreCase)
                .ThenBy(entry => entry.Key, StringComparer.Ordinal)
                .ToArray();

            if (matching.Length > 0)
                sections.Add(new SidebarAgentGroupSection(group, group.ToTitle(), matching));
        }

        return sections;
    }

    public static IReadOnlyList<LiveAgentEntry> SortByRecentActivity(IEnumerable<LiveAgentEntry> entries)
    {
        ArgumentNullException.ThrowIfNull(entries);
        return entries
            .OrderByDescending(entry => entry.ActivitySince)
            .ThenBy(entry => entry.State.SortPriority())
            .ThenBy(entry => entry.ConversationTitle, StringComparer.OrdinalIgnoreCase)
            .ThenBy(entry => entry.Key, StringComparer.Ordinal)
            .ToArray();
    }

    public static IReadOnlyList<LiveAgentEntry> OrderedForPanel(
        IEnumerable<LiveAgentEntry> entries,
        bool sortByRecentActivity,
        IReadOnlySet<SidebarAgentGroupKind>? collapsedGroups = null)
    {
        if (sortByRecentActivity)
            return SortByRecentActivity(entries);

        var sections = GroupByState(entries);
        var flattened = new List<LiveAgentEntry>();
        foreach (var section in sections)
        {
            if (collapsedGroups is not null && collapsedGroups.Contains(section.Group))
                continue;
            flattened.AddRange(section.Entries);
        }
        return flattened;
    }

    public static IReadOnlyList<LiveAgentEntry> OrderedForShortcuts(
        IEnumerable<LiveAgentEntry> entries,
        bool? sortByRecentActivity = null,
        IReadOnlySet<SidebarAgentGroupKind>? collapsedGroups = null,
        int maxCount = MaxShortcutCount)
    {
        ArgumentNullException.ThrowIfNull(entries);
        if (maxCount <= 0)
            return [];

        var sequence = sortByRecentActivity.HasValue
            ? OrderedForPanel(entries, sortByRecentActivity.Value, collapsedGroups)
            : entries;

        return sequence.Take(maxCount).ToArray();
    }

    public static LiveAgentEntry? GetShortcutTarget(
        IReadOnlyList<LiveAgentEntry> shortcutOrderedEntries,
        int shortcutNumber)
    {
        if (shortcutNumber < 1 || shortcutNumber > MaxShortcutCount || shortcutNumber > shortcutOrderedEntries.Count)
            return null;
        return shortcutOrderedEntries[shortcutNumber - 1];
    }

    public static string FormatElapsed(DateTimeOffset since, DateTimeOffset now)
    {
        var totalSeconds = Math.Max(0L, (long)(now - since).TotalSeconds);
        if (totalSeconds < 60)
            return "<1m";

        var minutes = totalSeconds / 60;
        if (minutes < 60)
            return $"{minutes}m";

        var hours = minutes / 60;
        if (hours < 24)
            return $"{hours}h";

        var days = hours / 24;
        return $"{days}d";
    }

    private static List<SessionState> OrderSessionsForSidebar(
        WorkspaceState workspace,
        IReadOnlyDictionary<Guid, ProjectState> projectsById)
    {
        var ordered = new List<SessionState>(workspace.Sessions.Count);
        var emitted = new HashSet<Guid>();

        void AddSession(SessionState session)
        {
            if (emitted.Add(session.Id))
                ordered.Add(session);
        }

        void AddProjectSessions(ProjectState project)
        {
            if (project.IsArchived)
                return;
            foreach (var session in workspace.Sessions)
            {
                if (session.ProjectId == project.Id)
                    AddSession(session);
            }
        }

        void AddMachineScope(Guid? connectionId)
        {
            foreach (var space in workspace.Spaces.Where(s => s.ConnectionId == connectionId))
            {
                foreach (var project in workspace.Projects.Where(p => !p.IsArchived && p.SpaceId == space.Id))
                    AddProjectSessions(project);

                foreach (var session in workspace.Sessions.Where(s => s.ProjectId is null && s.SpaceId == space.Id))
                    AddSession(session);
            }

            foreach (var project in workspace.Projects.Where(p => !p.IsArchived && p.SpaceId is null && p.Location.ConnectionId == connectionId))
                AddProjectSessions(project);

            foreach (var session in workspace.Sessions.Where(s => s.ProjectId is null && s.SpaceId is null && s.Location.ConnectionId == connectionId))
                AddSession(session);
        }

        // Local & WSL first, then each configured SSH machine in order.
        AddMachineScope(connectionId: null);
        foreach (var connection in workspace.Connections)
            AddMachineScope(connection.Id);

        // Append any remaining non-archived sessions (e.g., cross-space or orphaned connection references).
        foreach (var session in workspace.Sessions)
        {
            if (session.ProjectId is Guid pid && projectsById.TryGetValue(pid, out var proj) && proj.IsArchived)
                continue;
            AddSession(session);
        }

        return ordered;
    }

    private static string FirstNonEmpty(params string?[] candidates)
    {
        foreach (var candidate in candidates)
        {
            if (!string.IsNullOrWhiteSpace(candidate))
                return candidate.Trim();
        }
        return "Agent";
    }
}
