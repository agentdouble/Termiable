using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;
using Mimpli.Windows.Terminal;
using Mimpli.Windows.Control;

namespace Mimpli.Windows.Workspace;

internal sealed class WorkspaceState
{
    public List<SpaceState> Spaces { get; set; } = [];
    public List<ProjectState> Projects { get; set; } = [];
    public List<SessionState> Sessions { get; set; } = [];
    public List<SshConnection> Connections { get; set; } = [];
    public List<ArchivedWorktree> Archives { get; set; } = [];
    public Preferences Preferences { get; set; } = new();
    public Guid? SelectedSession { get; set; }
}

internal sealed class SpaceState
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Name { get; set; } = "Space";
    public bool Collapsed { get; set; }
}

internal sealed class ProjectState
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Name { get; set; } = "Project";
    public ExecutionLocation Location { get; set; } = ExecutionLocation.Home;
    public Guid? SpaceId { get; set; }
    public bool Collapsed { get; set; }
}

internal sealed class SessionState
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Name { get; set; } = "Terminal";
    public string? Conversation { get; set; }
    public Guid? SpaceId { get; set; }
    public Guid? ProjectId { get; set; }
    public string? RemoteProjectPath { get; set; }
    public ExecutionLocation Location { get; set; } = ExecutionLocation.Home;
    public IsolatedWorktree? Worktree { get; set; }
    public List<TerminalTabState> Tabs { get; set; } = [new()];
    public Guid? SelectedTab { get; set; }
    public List<BrowserTabState> BrowserTabs { get; set; } = [];
    public ExplorerState Explorer { get; set; } = new();
    public DockNode? Dock { get; set; }
    public Guid? FocusedDockTab { get; set; }

    [JsonIgnore]
    internal TerminalTabState ActiveTab => Tabs.FirstOrDefault(tab => tab.Id == SelectedTab) ?? Tabs[0];
}

internal sealed class TerminalTabState
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Name { get; set; } = "Terminal";
    public PaneNode Root { get; set; } = new();
    public Guid? SelectedPane { get; set; }

    [JsonIgnore]
    internal PaneState ActivePane => Root.Panes().FirstOrDefault(pane => pane.Id == SelectedPane) ?? Root.Panes().First();
}

internal sealed class PaneState
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string? Directory { get; set; }
    public Guid? CodexThread { get; set; }
}

internal sealed class PaneNode
{
    public PaneState? Pane { get; set; } = new();
    public PaneSplit? Split { get; set; }

    internal IEnumerable<PaneState> Panes() => Split is { } split
        ? split.First.Panes().Concat(split.Second.Panes())
        : Pane is { } pane ? [pane] : [];

    internal bool Divide(Guid id, bool vertical, PaneState pane)
    {
        if (Split is not null)
            return Split.First.Divide(id, vertical, pane) || Split.Second.Divide(id, vertical, pane);
        if (Pane?.Id != id) return false;
        Split = new() { First = new() { Pane = Pane }, Second = new() { Pane = pane }, Vertical = vertical };
        Pane = null;
        return true;
    }

    internal bool Remove(Guid id)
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

internal sealed class PaneSplit
{
    public PaneNode First { get; set; } = new();
    public PaneNode Second { get; set; } = new();
    public bool Vertical { get; set; }
    public double Fraction { get; set; } = 0.5;
}

internal sealed record IsolatedWorktree(ExecutionLocation Repository, ExecutionLocation Root, string Branch, string BaseCommit);
internal sealed record ArchivedWorktree(Guid Id, string ProjectName, IsolatedWorktree Worktree, ExecutionLocation Destination, bool Moved);

internal sealed class BrowserTabState
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public string Url { get; set; } = "about:blank";
    public string Title { get; set; } = "Chrome";
    public Guid? OwnerPaneId { get; set; }
}

internal sealed class ExplorerState
{
    public Guid Id { get; set; } = Guid.NewGuid();
    public bool Open { get; set; }
    public List<ExplorerDocumentState> Documents { get; set; } = [];
}

internal sealed record ExplorerDocumentState(ExecutionLocation File, bool Secondary);

internal sealed class DockNode
{
    public List<Guid> Tabs { get; set; } = [];
    public Guid? Selected { get; set; }
    public DockSplit? Split { get; set; }
}

internal sealed class DockSplit
{
    public DockNode First { get; set; } = new();
    public DockNode Second { get; set; } = new();
    public bool Vertical { get; set; }
    public double Fraction { get; set; } = 0.5;
}

internal sealed class Preferences
{
    public bool Dark { get; set; } = true;
    public bool HideSidebar { get; set; }
    public bool AgentBrowser { get; set; }
    public string TerminalTheme { get; set; } = "Mimpli";
    public TerminalColors? CustomColors { get; set; }
    public double FontSize { get; set; } = 14;
    public int History { get; set; } = 2000;
    public string ProjectsRoot { get; set; } = Path.Combine(ExecutionLocation.Home.Directory, "Projects");
    public Dictionary<string, string> Shortcuts { get; set; } = [];
}

internal sealed class WorkspaceStore(string directory)
{
    internal static string DefaultDirectory => AppChannel.Directory(AppChannel.Current);

    private string FilePath => Path.Combine(directory, "workspace.json");
    internal string DirectoryPath => directory;
    internal bool IsPrimary => string.Equals(directory, DefaultDirectory, StringComparison.OrdinalIgnoreCase);
    internal static JsonSerializerOptions Json { get; } = new(JsonSerializerDefaults.Web)
    {
        WriteIndented = true,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.CamelCase) }
    };

    internal WorkspaceState Load()
    {
        if (!File.Exists(FilePath)) return new();
        return JsonSerializer.Deserialize<WorkspaceState>(File.ReadAllBytes(FilePath), Json) ??
               throw new InvalidDataException("The workspace document is empty.");
    }

    internal void Save(WorkspaceState state)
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
            File.Delete(temporary);
        }
    }
}
