using System.IO;
using System.Text.Json.Serialization;
using System.Text.Json;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Terminal;
using Termiable.Core.Voice;

namespace Termiable.Core.Workspace;

public enum WorkspaceViewKind
{
    Projects,
    Cto,
    Settings,
    ArchivedProjects
}

public sealed record SavedAgentConversation(string Agent, string Id);

public sealed class WorkspaceState
{
    public List<SpaceState> Spaces { get; set; } = [];
    public List<ProjectState> Projects { get; set; } = [];
    public List<SessionState> Sessions { get; set; } = [];
    public List<SshConnection> Connections { get; set; } = [];
    public List<ArchivedWorktree> Archives { get; set; } = [];
    public Preferences Preferences { get; set; } = new();
    public CtoState Cto { get; set; } = new();
    public Guid? SelectedSession { get; set; }
    public Guid? ActiveConnectionId { get; set; }
    public string? ActiveDistribution { get; set; }
}

public sealed class SpaceState
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Name { get; set; } = "Space";
    public bool Collapsed { get; set; }
    public Guid? ConnectionId { get; set; }
    public string? Distribution { get; set; }
}

public sealed class ProjectState
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Name { get; set; } = "Project";
    public ExecutionLocation Location { get; set; } = ExecutionLocation.Home;
    public Guid? SpaceId { get; set; }
    public bool Collapsed { get; set; }
    public DateTimeOffset? ArchivedAt { get; set; }

    [JsonIgnore]
    public bool IsArchived => ArchivedAt.HasValue;
}

public sealed class SessionState
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Name { get; set; } = "Terminal";
    public string? Conversation { get; set; }
    public List<string> AgentApplications { get; set; } = [];
    public Guid? SpaceId { get; set; }
    public Guid? ProjectId { get; set; }
    public string? RemoteProjectPath { get; set; }
    public ExecutionLocation Location { get; set; } = ExecutionLocation.Home;
    public IsolatedWorktree? Worktree { get; set; }
    public List<TerminalTabState> Tabs { get; set; } = [new()];
    public Guid? SelectedTab { get; set; }
    public List<BrowserTabState> BrowserTabs { get; set; } = [];
    public List<ChatableTabState> ChatableTabs { get; set; } = [];
    public Guid? SelectedChatableTab { get; set; }
    public ExplorerState Explorer { get; set; } = new();
    public GitDiffTabState GitDiff { get; set; } = new();
    public DockNode? Dock { get; set; }
    public Guid? FocusedDockTab { get; set; }

    [JsonIgnore]
    public TerminalTabState ActiveTab => Tabs.FirstOrDefault(tab => tab.Id == SelectedTab) ?? Tabs[0];
}

public sealed class TerminalTabState
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Name { get; set; } = "Terminal";
    public PaneNode Root { get; set; } = new();
    public Guid? SelectedPane { get; set; }

    [JsonIgnore]
    public PaneState ActivePane => Root.Panes().FirstOrDefault(pane => pane.Id == SelectedPane) ?? Root.Panes().First();
}

public sealed class PaneState
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string? Directory { get; set; }
    public Guid? CodexThread { get; set; }
    public SavedAgentConversation? AgentConversation { get; set; }

    [JsonIgnore]
    public SavedAgentConversation? EffectiveConversation
    {
        get
        {
            if (AgentConversation is { Id.Length: > 0 } saved)
                return saved;
            if (CodexThread is Guid legacy)
                return new SavedAgentConversation("codex", legacy.ToString());
            return null;
        }
        set
        {
            AgentConversation = value;
            CodexThread = value is { Agent: "codex" } && Guid.TryParse(value.Id, out var parsed)
                ? parsed
                : null;
        }
    }
}

public sealed class PaneNode
{
    public PaneState? Pane { get; set; } = new();
    public PaneSplit? Split { get; set; }

    public IEnumerable<PaneState> Panes() => Split is { } split
        ? split.First.Panes().Concat(split.Second.Panes())
        : Pane is { } pane ? [pane] : [];

    public bool Divide(Guid id, bool vertical, PaneState pane)
    {
        if (Split is not null)
            return Split.First.Divide(id, vertical, pane) || Split.Second.Divide(id, vertical, pane);
        if (Pane?.Id != id) return false;
        Split = new() { First = new() { Pane = Pane }, Second = new() { Pane = pane }, Vertical = vertical };
        Pane = null;
        return true;
    }

    public bool Remove(Guid id)
    {
        if (Split is not { } split) return false;
        var keep = split.First.Pane?.Id == id ? split.Second :
            split.Second.Pane?.Id == id ? split.First : null;
        if (keep is null) return split.First.Remove(id) || split.Second.Remove(id);
        Pane = keep.Pane;
        Split = keep.Split;
        return true;
    }
}

public sealed class PaneSplit
{
    public PaneNode First { get; set; } = new();
    public PaneNode Second { get; set; } = new();
    public bool Vertical { get; set; }
    public double Fraction { get; set; } = 0.5;
}

public sealed record IsolatedWorktree(ExecutionLocation Repository, ExecutionLocation Root, string Branch, string BaseCommit);
public sealed record ArchivedWorktree(Guid Id, string ProjectName, IsolatedWorktree Worktree, ExecutionLocation Destination, bool Moved);

public sealed class BrowserTabState
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Url { get; set; } = "about:blank";
    public string Title { get; set; } = "Chrome";
    public Guid? OwnerPaneId { get; set; }
    public bool NeedsApproval { get; set; }
}

public sealed class ChatableTabState
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Directory { get; set; } = "";
    public string Agent { get; set; } = "agy";
    public string? Title { get; set; }
    public bool IsCto { get; set; }
    public Dictionary<string, string> ConversationIds { get; set; } = [];
    public Dictionary<string, string> ModelOverrides { get; set; } = [];
    public Dictionary<string, string> EffortOverrides { get; set; } = [];
}

public sealed class ExplorerState
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public bool Open { get; set; }
    public List<ExplorerDocumentState> Documents { get; set; } = [];
    public List<string> ExpandedPaths { get; set; } = [];
    public string? SelectedPath { get; set; }
}

public sealed record ExplorerDocumentState(ExecutionLocation File, bool Secondary, bool Pinned = true);

public sealed class GitDiffTabState
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public bool Open { get; set; }
    public string? SelectedPath { get; set; }
    public string Scope { get; set; } = "all"; // "all" | "unstaged" | "staged"
    public string ViewMode { get; set; } = "unified"; // "unified" | "split"
    public string? RepositoryRoot { get; set; }
}

public sealed class DockNode
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public List<Guid> Tabs { get; set; } = [];
    public Guid? Selected { get; set; }
    public DockSplit? Split { get; set; }
}

public sealed class DockSplit
{
    public DockNode First { get; set; } = new();
    public DockNode Second { get; set; } = new();
    public bool Vertical { get; set; }
    public double Fraction { get; set; } = 0.5;
}

public sealed class Preferences
{
    public bool Dark { get; set; } = true;
    public string? Appearance { get; set; } // "system" | "day" | "night"
    public bool HideSidebar { get; set; }
    public double SidebarWidth { get; set; } = 228.0;
    public WindowsShellPreference WindowsShell { get; set; } = WindowsShellPreference.Auto;
    public bool AgentBrowser { get; set; }
    public string TerminalTheme { get; set; } = "Termiable";
    public TerminalColors? CustomColors { get; set; }
    public double FontSize { get; set; } = 13.5;
    public int History { get; set; } = 2000;
    public string ProjectsRoot { get; set; } = Path.Combine(ExecutionLocation.Home.Directory, "Projects");
    public Dictionary<string, string> Shortcuts { get; set; } = [];
    public GlobalDictationPreferences GlobalDictation { get; set; } = new();
    public double SidebarAgentsHeight { get; set; } = 200.0;
    public bool SidebarAgentsSortRecent { get; set; }
    public List<Guid> CollapsedMachineIds { get; set; } = [];

    [JsonIgnore]
    public InterfaceAppearanceMode AppearanceMode
    {
        get => WorkspaceTheme.ParseMode(Appearance, Dark);
        set
        {
            Appearance = WorkspaceTheme.FormatMode(value);
            if (value == InterfaceAppearanceMode.Night) Dark = true;
            else if (value == InterfaceAppearanceMode.Day) Dark = false;
            else Dark = WorkspaceTheme.DetectSystemDarkMode();
        }
    }

    [JsonIgnore]
    public bool EffectiveDark => WorkspaceTheme.ForMode(AppearanceMode).IsNight;
}

public sealed class WorkspaceStore(string directory)
{
    public static string DefaultDirectory => AppChannel.Directory(AppChannel.Current);

    private string FilePath => Path.Combine(directory, "workspace.json");
    public string DirectoryPath => directory;
    public bool IsPrimary => string.Equals(
        Path.TrimEndingDirectorySeparator(Path.GetFullPath(directory)),
        Path.TrimEndingDirectorySeparator(Path.GetFullPath(DefaultDirectory)),
        OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal);

    public static JsonSerializerOptions Json { get; } = new(JsonSerializerDefaults.Web)
    {
        WriteIndented = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.CamelCase) }
    };

    public WorkspaceState Load()
    {
        if (!File.Exists(FilePath)) return new();
        var loaded = JsonSerializer.Deserialize<WorkspaceState>(File.ReadAllBytes(FilePath), Json) ??
                     throw new InvalidDataException("The workspace document is empty.");
        // Clear stale live-only agent metadata on launch so only active processes show badges.
        foreach (var session in loaded.Sessions)
        {
            session.Conversation = null;
            session.AgentApplications.Clear();
            if (session.Tabs.Count == 0)
                session.Tabs.Add(new());
        }
        return loaded;
    }

    public void Save(WorkspaceState state)
    {
        Directory.CreateDirectory(directory);
        var temporary = FilePath + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            File.WriteAllBytes(temporary, JsonSerializer.SerializeToUtf8Bytes(state, Json));
            File.Move(temporary, FilePath, overwrite: true);
        }
        finally
        {
            if (File.Exists(temporary))
                File.Delete(temporary);
        }
    }
}
