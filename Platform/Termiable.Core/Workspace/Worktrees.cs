using System.IO;
using Termiable.Core.Execution;

namespace Termiable.Core.Workspace;

public sealed class Worktrees(WorkspaceState state, WorkspaceStore store)
{
    public async Task<(ExecutionLocation Location, IsolatedWorktree Worktree, bool Dirty)> Create(ProjectState project, Guid id)
    {
        var location = project.Location;
        if (location.Kind == HostKind.Ssh && SshSessions.IsWindowsHost(location.Connection(state.Connections)))
        {
            var conn = location.Connection(state.Connections);
            var cmd = WindowsRemoteShell.CreateWorktreeCommand(location.Directory, project.Id, id);
            var res = await CommandRunner.Execute(
                new(ExecutionLocation.SshExe, [.. conn.Arguments(false), cmd]),
                seconds: 60).ConfigureAwait(false);
            if (res.ExitCode != 0)
            {
                var err = WindowsRemoteShell.CleanStderr(res.StderrText);
                throw new InvalidOperationException(string.IsNullOrWhiteSpace(err) ? "Création du worktree Windows impossible." : err);
            }
            using var doc = System.Text.Json.JsonDocument.Parse(res.StdoutText.Trim());
            var rootEl = doc.RootElement;
            var repo = location with { Directory = rootEl.GetProperty("repository").GetString()! };
            var dest = location with { Directory = rootEl.GetProperty("root").GetString()! };
            var startPath = location with { Directory = rootEl.GetProperty("path").GetString()! };
            var createdBranch = rootEl.GetProperty("branch").GetString()!;
            var createdCommit = rootEl.GetProperty("commit").GetString()!;
            var isDirty = rootEl.TryGetProperty("dirty", out var dEl) && dEl.GetBoolean();
            return (startPath, new(repo, dest, createdBranch, createdCommit), isDirty);
        }

        var repository = location with { Directory = await GitText(location, "rev-parse", "--show-toplevel").ConfigureAwait(false) };
        var commit = await GitText(location, "rev-parse", "--verify", "HEAD^{commit}").ConfigureAwait(false);
        var prefix = (await GitText(location, "rev-parse", "--show-prefix").ConfigureAwait(false)).TrimEnd('/');
        if (prefix.Length > 0) await Git(location, "cat-file", "-e", commit + ":" + prefix).ConfigureAwait(false);
        var dirty = (await GitText(location, "status", "--porcelain").ConfigureAwait(false)).Length > 0;
        var directory = await Base(project.Location, "Worktrees", project.Id.ToString(), id.ToString()).ConfigureAwait(false);
        var destination = directory with { Directory = directory.Combine(repository.Name) };
        var branch = "termish/" + id.ToString("D").ToLowerInvariant();
        await Git(repository, "worktree", "add", "-b", branch, "--", destination.Directory, commit).ConfigureAwait(false);
        var start = prefix.Length == 0 ? destination : destination with { Directory = destination.Combine(prefix) };
        return (start, new(repository, destination, branch, commit), dirty);
    }

    public async Task<ArchivedWorktree> ArchivePlan(SessionState session, string name)
    {
        var worktree = session.Worktree ?? throw new InvalidOperationException("The session has no worktree.");
        var baseDirectory = await Base(worktree.Root, "Archives", session.Id.ToString()).ConfigureAwait(false);
        var destination = baseDirectory with { Directory = baseDirectory.Combine(worktree.Root.Name) };
        return new(session.Id, name, worktree, destination, false);
    }

    public async Task<ArchivedWorktree> Move(ArchivedWorktree archive)
    {
        if (archive.Moved || InUse(archive.Worktree.Root)) return archive;
        var paths = await Registered(archive.Worktree.Repository).ConfigureAwait(false);
        var comparer = Comparer(archive.Destination);
        if (paths.Contains(archive.Destination.Directory, comparer) &&
            !paths.Contains(archive.Worktree.Root.Directory, comparer))
        {
            await Verify(archive, archive.Destination).ConfigureAwait(false);
            return archive with { Moved = true };
        }
        await Verify(archive, archive.Worktree.Root).ConfigureAwait(false);
        await Git(archive.Worktree.Repository, "worktree", "move", "--",
            archive.Worktree.Root.Directory, archive.Destination.Directory).ConfigureAwait(false);
        return archive with { Moved = true };
    }

    public async Task Remove(ArchivedWorktree archive)
    {
        if (!archive.Moved || InUse(archive.Destination))
            throw new InvalidOperationException("The worktree is still in use or its move is pending.");
        if ((await Registered(archive.Worktree.Repository).ConfigureAwait(false))
            .Contains(archive.Destination.Directory, Comparer(archive.Destination)))
        {
            await Verify(archive, archive.Destination).ConfigureAwait(false);
            await Git(archive.Worktree.Repository, "worktree", "remove", "--force", "--", archive.Destination.Directory)
                .ConfigureAwait(false);
        }
        else if (archive.Destination.Kind == HostKind.Local && Directory.Exists(archive.Destination.Directory))
        {
            Directory.Delete(archive.Destination.Directory, recursive: true);
        }
    }

    public async Task<bool> IsDirty(ArchivedWorktree archive)
    {
        try
        {
            var location = archive.Moved ? archive.Destination : archive.Worktree.Root;
            return (await GitText(location, "status", "--porcelain").ConfigureAwait(false)).Length > 0;
        }
        catch
        {
            return false;
        }
    }

    private async Task Verify(ArchivedWorktree archive, ExecutionLocation location)
    {
        var folder = await GitText(location, "rev-parse", "--show-toplevel").ConfigureAwait(false);
        var branch = await GitText(location, "branch", "--show-current").ConfigureAwait(false);
        if (location.UsesWindowsPaths) folder = folder.Replace('/', '\\');
        if (!Comparer(location).Equals(folder, location.Directory) || branch != archive.Worktree.Branch)
            throw new InvalidOperationException("The folder no longer matches the recorded Git worktree.");
    }

    public async Task<long> Size(ArchivedWorktree archive)
    {
        var location = archive.Moved ? archive.Destination : archive.Worktree.Root;
        if (location.Kind == HostKind.Local)
        {
            return await Task.Run(() =>
            {
                var info = new DirectoryInfo(location.Directory);
                if (!info.Exists) return 0L;
                return info.EnumerateFiles("*", new EnumerationOptions
                {
                    RecurseSubdirectories = true,
                    IgnoreInaccessible = true,
                    AttributesToSkip = FileAttributes.ReparsePoint
                }).Sum(file => file.Length);
            }).ConfigureAwait(false);
        }
        var output = CommandRunner.Decode(await CommandRunner.Run(
            (location with { Directory = "~" }).Command(state.Connections, "du", "-sk", location.Directory),
            seconds: 12).ConfigureAwait(false));
        var first = output.Split(['\t', ' '], StringSplitOptions.RemoveEmptyEntries).FirstOrDefault();
        return long.TryParse(first, out var blocks) ? checked(blocks * 1024) : 0;
    }

    public bool InUse(ExecutionLocation path)
    {
        // Include archived projects as well so their referenced worktrees remain protected until project removal.
        return state.Projects.Select(project => project.Location)
            .Concat(state.Sessions.SelectMany(session => session.Tabs.SelectMany(tab => tab.Root.Panes())
                .Select(pane => session.Location with { Directory = pane.Directory ?? session.Location.Directory })
                .Prepend(session.Location)))
            .Any(location => IsWithin(location, path));
    }

    private static bool IsWithin(ExecutionLocation location, ExecutionLocation root)
    {
        if (location.Kind != root.Kind || location.Distribution != root.Distribution || location.ConnectionId != root.ConnectionId)
            return false;
        var win = location.UsesWindowsPaths;
        var comparer = win ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        var separator = win ? '\\' : '/';
        var directory = location.Directory.Replace('/', separator).TrimEnd(separator);
        var prefix = root.Directory.Replace('/', separator).TrimEnd(separator);
        return directory.Equals(prefix, comparer) || directory.StartsWith(prefix + separator, comparer);
    }

    private async Task<ExecutionLocation> Base(ExecutionLocation target, string folder, params string[] components)
    {
        if (target.Kind == HostKind.Local)
        {
            var directory = Path.Combine([store.DirectoryPath, folder, .. components]);
            Directory.CreateDirectory(directory);
            return target with { Directory = directory };
        }
        var home = target with { Directory = "~" };
        var relative = string.Join('/', new[] { ".local", "share", "termish", folder.ToLowerInvariant() }.Concat(components));
        const string script = "set -eu\nmkdir -p -- \"$HOME/$1\"\ncd -- \"$HOME/$1\"\npwd -P";
        var output = await CommandRunner.Run(home.Command(state.Connections, "/bin/sh", "-c", script, "mimpli", relative))
            .ConfigureAwait(false);
        return target with { Directory = CommandRunner.Decode(output).TrimEnd('\r', '\n') };
    }

    private static StringComparer Comparer(ExecutionLocation location) =>
        location.UsesWindowsPaths ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;

    private async Task<string[]> Registered(ExecutionLocation location)
    {
        var output = await GitText(location, "worktree", "list", "--porcelain", "-z").ConfigureAwait(false);
        return output.Split('\0')
            .Where(line => line.StartsWith("worktree ", StringComparison.Ordinal))
            .Select(line => location.UsesWindowsPaths ? line[9..].Replace('/', '\\') : line[9..])
            .ToArray();
    }

    private async Task<string> GitText(ExecutionLocation location, params string[] args) =>
        CommandRunner.Decode(await Git(location, args).ConfigureAwait(false)).TrimEnd('\r', '\n');

    private Task<byte[]> Git(ExecutionLocation location, params string[] args) =>
        CommandRunner.Run(location.Command(state.Connections, "git", args), seconds: 60);
}
