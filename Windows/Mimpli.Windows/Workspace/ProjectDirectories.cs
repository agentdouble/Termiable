using System.IO;
using System.Text.Json;

namespace Mimpli.Windows.Workspace;

internal sealed record FolderListing(string Path, IReadOnlyList<string> Directories);

internal static class ProjectDirectories
{
    internal static async Task<ExecutionLocation> Validate(ExecutionLocation location, IReadOnlyList<SshConnection> connections)
    {
        if (location.Kind == HostKind.Windows)
        {
            var path = Environment.ExpandEnvironmentVariables(location.Directory);
            if (!Path.IsPathFullyQualified(path) || !Directory.Exists(path))
                throw new DirectoryNotFoundException("Choose an existing absolute folder.");
            return location with { Directory = Path.GetFullPath(path) };
        }
        var start = location with { Directory = "~" };
        if (location.Directory != "~" && !location.Directory.StartsWith("~/", StringComparison.Ordinal) &&
            !location.Directory.StartsWith('/'))
            throw new InvalidOperationException("Enter an absolute path or one starting with ~/.");
        const string script = """
            case "$1" in
                '~') path=$HOME ;;
                '~/'*) path="$HOME/${1#??}" ;;
                *) path=$1 ;;
            esac
            cd -P -- "$path" && pwd -P
            """;
        var result = await CommandRunner.Run(start.Command(connections, "/bin/sh", "-c", script, "mimpli", location.Directory))
            .ConfigureAwait(false);
        return location with { Directory = CommandRunner.Decode(result).TrimEnd('\r', '\n') };
    }

    internal static async Task<FolderListing> Browse(ExecutionLocation location, IReadOnlyList<SshConnection> connections)
    {
        if (location.Kind == HostKind.Windows)
            return await Task.Run(() => new FolderListing(location.Directory,
                Directory.EnumerateDirectories(location.Directory).Order(StringComparer.OrdinalIgnoreCase).ToArray())).ConfigureAwait(false);
        const string script = """
            import json, os, sys
            path = os.path.realpath(os.path.expanduser(sys.argv[1]))
            with os.scandir(path) as entries:
                folders = sorted((e.path for e in entries if e.is_dir()), key=str.casefold)
            print(json.dumps({'path': path, 'directories': folders}))
            """;
        var start = location with { Directory = "~" };
        var output = await CommandRunner.Run(start.Command(connections, "python3", "-c", script, location.Directory))
            .ConfigureAwait(false);
        return JsonSerializer.Deserialize<FolderListing>(output, WorkspaceStore.Json) ??
            throw new InvalidDataException("The folder listing is invalid.");
    }

    internal static async Task<ExecutionLocation> Create(ExecutionLocation root, string name,
        IReadOnlyList<SshConnection> connections)
    {
        ValidateName(name, root.Kind);
        if (root.Kind == HostKind.Windows)
        {
            if (!Path.IsPathFullyQualified(root.Directory)) throw new InvalidOperationException("Choose an absolute folder.");
            var folder = root.Combine(name);
            if (Directory.Exists(folder) || File.Exists(folder))
                throw new IOException("A file or folder with that name already exists.");
            Directory.CreateDirectory(folder);
            return root with { Directory = folder };
        }

        const string script = """
            import os, sys
            base = os.path.realpath(os.path.expanduser(sys.argv[1]))
            os.makedirs(base, exist_ok=True)
            path = os.path.join(base, sys.argv[2])
            os.mkdir(path)
            print(path)
            """;
        var start = root with { Directory = "~" };
        var result = await CommandRunner.Run(start.Command(connections, "python3", "-c", script, root.Directory, name))
            .ConfigureAwait(false);
        return root with { Directory = CommandRunner.Decode(result).TrimEnd('\r', '\n') };
    }

    internal static void ValidateName(string name, HostKind kind)
    {
        if (name is "" or "." or ".." || name.Any(c => c == '/' || char.IsControl(c)) ||
            kind == HostKind.Windows && (name.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0 ||
                name.EndsWith('.') || name.EndsWith(' ')))
            throw new InvalidOperationException("Enter a valid file or folder name.");
    }
}
