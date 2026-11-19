using System.IO;

namespace Mimpli.Windows.Workspace;

internal sealed class Worktrees(WorkspaceState state, WorkspaceStore store)
{
    internal async Task<(ExecutionLocation Location, IsolatedWorktree Worktree, bool Dirty)> Create(ProjectState project, Guid id)
    {
        var location = project.Location;
        var repository = location with { Directory = await GitText(location, "rev-parse", "--show-toplevel") };
        var commit = await GitText(location, "rev-parse", "--verify", "HEAD^{commit}");
        var prefix = (await GitText(location, "rev-parse", "--show-prefix")).TrimEnd('/');
        if (prefix.Length > 0) await Git(location, "cat-file", "-e", commit + ":" + prefix);
        var dirty = (await GitText(location, "status", "--porcelain")).Length > 0;
        var directory = await Base(project.Location, "Worktrees", project.Id.ToString(), id.ToString());
        var destination = directory with { Directory = directory.Combine(repository.Name) };
        var branch = "termish/" + id.ToString();
        await Git(repository, "worktree", "add", "-b", branch, "--", destination.Directory, commit);
        var start = prefix.Length == 0 ? destination : destination with { Directory = destination.Combine(prefix) };
        return (start, new(repository, destination, branch, commit), dirty);
    }

    internal async Task<ArchivedWorktree> ArchivePlan(SessionState session, string name)
    {
        var worktree = session.Worktree ?? throw new InvalidOperationException("The session has no worktree.");
        var baseDirectory = await Base(worktree.Root, "Archives", session.Id.ToString());
        var destination = baseDirectory with { Directory = baseDirectory.Combine(worktree.Root.Name) };
        return new(session.Id, name, worktree, destination, false);
    }

    internal async Task<ArchivedWorktree> Move(ArchivedWorktree archive)
    {
        if (archive.Moved || InUse(archive.Worktree.Root)) return archive;
        var paths = await Registered(archive.Worktree.Repository);
        if (paths.Contains(archive.Destination.Directory, Comparer(archive.Destination.Kind)) &&
            !paths.Contains(archive.Worktree.Root.Directory, Comparer(archive.Destination.Kind)))
        {
            await Verify(archive, archive.Destination);
            return archive with { Moved = true };
        }
        await Verify(archive, archive.Worktree.Root);
        await Git(archive.Worktree.Repository, "worktree", "move", "--", archive.Worktree.Root.Directory,
            archive.Destination.Directory);
        return archive with { Moved = true };
    }

    internal async Task Remove(ArchivedWorktree archive)
    {
        if (!archive.Moved || InUse(archive.Destination))
            throw new InvalidOperationException("The worktree is still in use or its move is pending.");
        if ((await Registered(archive.Worktree.Repository)).Contains(archive.Destination.Directory, Comparer(archive.Destination.Kind)))
        {
            await Verify(archive, archive.Destination);
            await Git(archive.Worktree.Repository, "worktree", "remove", "--force", "--", archive.Destination.Directory);
        }
    }

    private async Task Verify(ArchivedWorktree archive, ExecutionLocation location)
    {
        var folder = await GitText(location, "rev-parse", "--show-toplevel");
        var branch = await GitText(location, "branch", "--show-current");
        if (location.Kind == HostKind.Windows) folder = folder.Replace('/', '\\');
        if (!Comparer(location.Kind).Equals(folder, location.Directory) || branch != archive.Worktree.Branch)
            throw new InvalidOperationException("The folder no longer matches the recorded Git worktree.");
    }

    internal async Task<long> Size(ArchivedWorktree archive)
    {
        var location = archive.Moved ? archive.Destination : archive.Worktree.Root;
        if (location.Kind == HostKind.Windows)
        {
            return await Task.Run(() => new DirectoryInfo(location.Directory).EnumerateFiles("*", new EnumerationOptions
                { RecurseSubdirectories = true, IgnoreInaccessible = true, AttributesToSkip = FileAttributes.ReparsePoint })
                .Sum(file => file.Length));
        }
        var output = CommandRunner.Decode(await CommandRunner.Run((location with { Directory = "~" })
            .Command(state.Connections, "du", "-sk", location.Directory), seconds: 12));
        var first = output.Split(['\t', ' '], StringSplitOptions.RemoveEmptyEntries).FirstOrDefault();
        return long.TryParse(first, out var blocks) ? checked(blocks * 1024) : 0;
    }

    private bool InUse(ExecutionLocation path)
    {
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
        var comparer = location.Kind == HostKind.Windows ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        var separator = location.Kind == HostKind.Windows ? '\\' : '/';
        var directory = location.Directory.Replace('/', separator).TrimEnd(separator);
        var prefix = root.Directory.Replace('/', separator).TrimEnd(separator);
        return directory.Equals(prefix, comparer) || directory.StartsWith(prefix + separator, comparer);
    }

    private async Task<ExecutionLocation> Base(ExecutionLocation target, string folder, params string[] components)
    {
        if (target.Kind == HostKind.Windows)
        {
            var directory = Path.Combine([store.DirectoryPath, folder, .. components]);
            Directory.CreateDirectory(directory);
            return target with { Directory = directory };
        }
        var home = target with { Directory = "~" };
        var relative = string.Join('/', new[] { ".local", "share", "termish", folder.ToLowerInvariant() }.Concat(components));
        var script = "set -eu\nmkdir -p -- \"$HOME/$1\"\ncd -- \"$HOME/$1\"\npwd -P";
        var output = await CommandRunner.Run(home.Command(state.Connections, "/bin/sh", "-c", script, "mimpli", relative));
        return target with { Directory = CommandRunner.Decode(output).TrimEnd('\r', '\n') };
    }

    private static StringComparer Comparer(HostKind kind) => kind == HostKind.Windows ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;

    private async Task<string[]> Registered(ExecutionLocation location)
    {
        var output = await GitText(location, "worktree", "list", "--porcelain", "-z");
        return output.Split('\0').Where(line => line.StartsWith("worktree ", StringComparison.Ordinal))
            .Select(line => location.Kind == HostKind.Windows ? line[9..].Replace('/', '\\') : line[9..]).ToArray();
    }

    private async Task<string> GitText(ExecutionLocation location, params string[] args)
        => CommandRunner.Decode(await Git(location, args)).TrimEnd('\r', '\n');

    private Task<byte[]> Git(ExecutionLocation location, params string[] args)
        => CommandRunner.Run(location.Command(state.Connections, "git", args), seconds: 60);
}
