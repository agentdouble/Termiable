using System.IO;
using System.Text.Json;
using Termiable.Core.Execution;
using Termiable.Core.Identity;

namespace Termiable.Core.Workspace;

public static class ProjectDirectories
{
    private const string BrowseScript = """
        import json, os, sys
        target = os.path.expanduser(sys.argv[1])
        target = os.path.realpath(target)
        if not os.path.isdir(target): raise NotADirectoryError(target)
        folders = []
        with os.scandir(target) as entries:
            for e in entries:
                try:
                    if e.is_dir() and not e.name.startswith('.'):
                        folders.append(e.name)
                except OSError:
                    continue
        parent = os.path.dirname(target.rstrip('/')) or '/'
        print(json.dumps({'path': target, 'parent': parent, 'folders': sorted(folders, key=str.casefold)}))
        """;

    public static void ValidateName(string name)
    {
        if (string.IsNullOrWhiteSpace(name) || name.Length > 120 || name is "." or ".." ||
            name.Any(c => c is '/' or '\\' || char.IsControl(c)))
            throw new InvalidOperationException("Enter a valid folder name without path separators.");
    }

    public static async Task<ExecutionLocation> Validate(ExecutionLocation location, IReadOnlyList<SshConnection> connections)
    {
        if (string.IsNullOrWhiteSpace(location.Directory) || location.Directory.Any(char.IsControl))
            throw new InvalidOperationException("Enter a valid folder path.");

        if (location.Kind == HostKind.Local)
        {
            var expanded = Path.GetFullPath(AppChannel.ExpandHome(location.Directory));
            if (!Directory.Exists(expanded))
                throw new DirectoryNotFoundException($"Folder not found: {expanded}");
            return location with { Directory = expanded };
        }

        var home = location with { Directory = "~" };
        const string script = "set -eu\ncd -- \"$1\"\npwd -P";
        var target = location.Directory == "~" || location.Directory.StartsWith("~/", StringComparison.Ordinal)
            ? null
            : location.Directory;
        byte[] output;
        if (target is not null)
        {
            output = await CommandRunner.Run(home.Command(connections, "/bin/sh", "-c", script, "mimpli", target))
                .ConfigureAwait(false);
        }
        else
        {
            var suffix = location.Directory.Length > 2 ? location.Directory[2..] : "";
            const string homeScript = "set -eu\ncd -- \"$HOME${1:+/$1}\"\npwd -P";
            output = await CommandRunner.Run(home.Command(connections, "/bin/sh", "-c", homeScript, "mimpli", suffix))
                .ConfigureAwait(false);
        }
        var resolved = CommandRunner.Decode(output).TrimEnd('\r', '\n');
        return location with { Directory = resolved };
    }

    public static async Task<ExecutionLocation> Create(ExecutionLocation parent, string name, IReadOnlyList<SshConnection> connections)
    {
        ValidateName(name);
        if (parent.Kind == HostKind.Local)
        {
            var root = Path.GetFullPath(AppChannel.ExpandHome(parent.Directory));
            var created = Path.Combine(root, name);
            Directory.CreateDirectory(created);
            return parent with { Directory = created };
        }

        var home = parent with { Directory = "~" };
        var baseDir = parent.Directory == "~" ? "$HOME" :
            parent.Directory.StartsWith("~/", StringComparison.Ordinal) ? "$HOME/" + parent.Directory[2..] : parent.Directory;
        var script = parent.Directory == "~" || parent.Directory.StartsWith("~/", StringComparison.Ordinal)
            ? "set -eu\nmkdir -p -- \"$HOME${1:+/$1}/$2\"\ncd -- \"$HOME${1:+/$1}/$2\"\npwd -P"
            : "set -eu\nmkdir -p -- \"$1/$2\"\ncd -- \"$1/$2\"\npwd -P";
        var arg1 = parent.Directory == "~" ? "" :
            parent.Directory.StartsWith("~/", StringComparison.Ordinal) ? parent.Directory[2..] : baseDir;
        var output = await CommandRunner.Run(home.Command(connections, "/bin/sh", "-c", script, "mimpli", arg1, name))
            .ConfigureAwait(false);
        return parent with { Directory = CommandRunner.Decode(output).TrimEnd('\r', '\n') };
    }

    public static async Task<(string Path, string Parent, string[] Folders)> Browse(
        ExecutionLocation location,
        IReadOnlyList<SshConnection> connections)
    {
        if (location.Kind == HostKind.Local)
        {
            var full = Path.GetFullPath(AppChannel.ExpandHome(location.Directory));
            var info = new DirectoryInfo(full);
            if (!info.Exists) throw new DirectoryNotFoundException(full);
            var folders = info.EnumerateDirectories()
                .Where(d => !d.Name.StartsWith('.'))
                .Select(d => d.Name)
                .OrderBy(n => n, StringComparer.OrdinalIgnoreCase)
                .ToArray();
            var parent = info.Parent?.FullName ?? full;
            return (full, parent, folders);
        }

        var home = location with { Directory = "~" };
        var output = await CommandRunner.Run(home.Command(connections, "python3", "-c", BrowseScript, location.Directory))
            .ConfigureAwait(false);
        using var doc = JsonDocument.Parse(output);
        var root = doc.RootElement;
        return (
            root.GetProperty("path").GetString()!,
            root.GetProperty("parent").GetString()!,
            root.GetProperty("folders").EnumerateArray().Select(x => x.GetString()!).ToArray());
    }
}
