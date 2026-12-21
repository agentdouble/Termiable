using System.Text.Json;
using Termiable.Core.Execution;

namespace Termiable.Core.Workspace;

public static class RemoteCatalog
{
    private const string PublishScript = """
        import os, pathlib, sys, tempfile
        root = pathlib.Path.home() / '.local/share/termish/catalog'
        root.mkdir(mode=0o700, parents=True, exist_ok=True)
        payload = sys.stdin.buffer.read(4 * 1024 * 1024 + 1)
        if len(payload) > 4 * 1024 * 1024: raise ValueError('Session metadata is too large.')
        fd, name = tempfile.mkstemp(dir=root)
        try:
            with os.fdopen(fd, 'wb') as handle:
                handle.write(payload)
            os.chmod(name, 0o600)
            os.replace(name, root / (sys.argv[1].lower() + '.json'))
        finally:
            if os.path.exists(name): os.unlink(name)
        """;

    private const string ListScript = """
        import json, pathlib, subprocess, sys, uuid
        root = pathlib.Path.home() / '.local/share/termish/catalog'
        found = []
        if root.is_dir():
            for path in root.glob('*.json'):
                try:
                    if path.stat().st_size > 4 * 1024 * 1024: continue
                    row = json.loads(path.read_bytes())
                    if row.get('projectPath') != sys.argv[1]: continue
                    panes = [str(uuid.UUID(identifier)) for identifier in row['paneIDs']]
                    if any(subprocess.run(['tmux', '-L', 'termish', 'has-session', '-t', '=termish-' + pane],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0 for pane in panes):
                        found.append(row)
                except (OSError, ValueError, KeyError, TypeError): continue
        print(json.dumps(found))
        """;

    public static byte[] Encode(SessionState session)
    {
        var panes = session.Tabs.SelectMany(tab => tab.Root.Panes()).Select(pane => pane.Id).ToArray();
        return JsonSerializer.SerializeToUtf8Bytes(new
        {
            projectPath = session.RemoteProjectPath ?? session.Location.Directory,
            paneIDs = panes,
            session = new
            {
                id = session.Id,
                title = session.Name,
                directory = session.Location.Directory,
                remoteProjectPath = session.RemoteProjectPath ?? session.Location.Directory,
                selectedRemoteTabID = session.ActiveTab.Id,
                workspace = session.Worktree is { } worktree ? new
                {
                    path = session.Location.Directory,
                    rootPath = worktree.Root.Directory,
                    branch = worktree.Branch,
                    baseCommit = worktree.BaseCommit
                } : null,
                remoteTabs = session.Tabs.Select((tab, index) => new
                {
                    id = tab.Id,
                    number = index + 1,
                    activePaneID = tab.ActivePane.Id,
                    layout = EncodeLayout(tab.Root),
                    dividerFractions = Fractions(tab.Root)
                })
            }
        });
    }

    private static object EncodeLayout(PaneNode node)
    {
        if (node.Pane is { } pane) return new { pane = new { _0 = pane.Id } };
        var split = node.Split ?? throw new InvalidOperationException("The remote pane layout is invalid.");
        return new
        {
            split = new
            {
                _0 = split.Vertical ? "down" : "right",
                _1 = EncodeLayout(split.First),
                _2 = EncodeLayout(split.Second)
            }
        };
    }

    private static IEnumerable<double> Fractions(PaneNode node) => node.Split is { } split
        ? Fractions(split.First).Prepend(split.Fraction).Concat(Fractions(split.Second))
        : [];

    public static SessionState? Decode(JsonElement entry, ProjectState project)
    {
        try
        {
            var json = entry.GetProperty("session");
            var location = project.Location with { Directory = OptionalText(json, "directory") ?? project.Location.Directory };
            var identifier = json.GetProperty("id").GetGuid();
            var model = new SessionState
            {
                Id = identifier,
                Name = OptionalText(json, "title") ?? "Terminal",
                Location = location,
                ProjectId = project.Id,
                SpaceId = project.SpaceId,
                RemoteProjectPath = project.Location.Directory,
                Tabs = []
            };
            if (json.TryGetProperty("workspace", out var workspace) && workspace.ValueKind == JsonValueKind.Object)
            {
                var path = workspace.GetProperty("path").GetString()!;
                model.Location = location with { Directory = path };
                model.Worktree = new(project.Location,
                    location with { Directory = OptionalText(workspace, "rootPath") ?? path },
                    workspace.GetProperty("branch").GetString()!,
                    workspace.GetProperty("baseCommit").GetString()!);
            }
            var panes = new HashSet<Guid>();
            if (json.TryGetProperty("remoteTabs", out var tabs) && tabs.ValueKind == JsonValueKind.Array)
            {
                foreach (var tab in tabs.EnumerateArray())
                {
                    var fractions = tab.TryGetProperty("dividerFractions", out var list) && list.ValueKind == JsonValueKind.Array
                        ? new Queue<double>(list.EnumerateArray().Select(value => value.GetDouble()))
                        : new Queue<double>();
                    model.Tabs.Add(new()
                    {
                        Id = tab.GetProperty("id").GetGuid(),
                        SelectedPane = tab.GetProperty("activePaneID").GetGuid(),
                        Name = "Terminal " + tab.GetProperty("number").GetInt32(),
                        Root = DecodeLayout(tab.GetProperty("layout"), fractions, panes)
                    });
                }
            }
            if (model.Tabs.Count == 0)
                model.Tabs.Add(new() { Root = new() { Pane = new() { Id = identifier } } });
            if (json.TryGetProperty("selectedRemoteTabID", out var selected) && selected.ValueKind == JsonValueKind.String)
                model.SelectedTab = selected.GetGuid();
            return model;
        }
        catch (Exception error) when (error is InvalidOperationException or KeyNotFoundException or FormatException)
        {
            return null;
        }
    }

    private static PaneNode DecodeLayout(JsonElement node, Queue<double> fractions, HashSet<Guid> panes)
    {
        if (node.TryGetProperty("pane", out var leaf))
        {
            var id = leaf.GetProperty("_0").GetGuid();
            if (!panes.Add(id)) throw new InvalidOperationException("Repeated terminal ID.");
            return new() { Pane = new() { Id = id } };
        }
        var branch = node.GetProperty("split");
        var direction = branch.GetProperty("_0").GetString();
        var fraction = fractions.Count > 0 ? fractions.Dequeue() : .5;
        return new()
        {
            Pane = null,
            Split = new()
            {
                First = DecodeLayout(branch.GetProperty("_1"), fractions, panes),
                Second = DecodeLayout(branch.GetProperty("_2"), fractions, panes),
                Vertical = direction == "down",
                Fraction = double.IsFinite(fraction) ? Math.Clamp(fraction, .05, .95) : .5
            }
        };
    }

    private static string? OptionalText(JsonElement value, string key) =>
        value.TryGetProperty(key, out var child) && child.ValueKind == JsonValueKind.String ? child.GetString() : null;

    public static Task Publish(ExecutionLocation origin, IReadOnlyList<SshConnection> connections, Guid id, byte[] payload) =>
        CommandRunner.Run((origin with { Directory = "~" }).Command(connections, "python3", "-c", PublishScript, id.ToString()), payload);

    public static async Task<SessionState[]> Discover(ProjectState project, IReadOnlyList<SshConnection> connections)
    {
        var home = project.Location with { Directory = "~" };
        var output = await CommandRunner.Run(home.Command(connections, "python3", "-c", ListScript, project.Location.Directory))
            .ConfigureAwait(false);
        using var document = JsonDocument.Parse(output);
        return document.RootElement.EnumerateArray().Select(entry => Decode(entry, project)).OfType<SessionState>().ToArray();
    }

    public static Task Remove(ExecutionLocation origin, IReadOnlyList<SshConnection> connections, Guid id)
    {
        const string script = "rm -f -- \"$HOME/.local/share/termish/catalog/$1.json\"";
        return CommandRunner.Run((origin with { Directory = "~" }).Command(connections, "/bin/sh", "-c", script, "mimpli", id.ToString().ToLowerInvariant()));
    }
}
