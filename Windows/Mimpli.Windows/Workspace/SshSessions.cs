using System.Collections.Concurrent;
using System.IO;
using System.Text.Json;

namespace Mimpli.Windows.Workspace;

internal static class SshSessions
{
    private static readonly ConcurrentDictionary<SshConnection, Lazy<Task>> Prepared = new();

    private const string InstallScript = """
        import base64, json, os, sys, tempfile
        root = os.path.expanduser('~/.local/share/termish/ssh-v1')
        os.makedirs(root, mode=0o700, exist_ok=True)
        for name, encoded in json.load(sys.stdin).items():
            path = os.path.join(root, name)
            os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
            data = base64.b64decode(encoded)
            if os.path.isfile(path):
                with open(path, 'rb') as f:
                    if f.read() == data: continue
            fd, temporary = tempfile.mkstemp(dir=os.path.dirname(path))
            try:
                with os.fdopen(fd, 'wb') as f: f.write(data)
                os.chmod(temporary, 0o700)
                os.replace(temporary, path)
            finally:
                if os.path.exists(temporary): os.unlink(temporary)
        """;

    internal static async Task Prepare(SshConnection connection)
    {
        var install = Prepared.GetOrAdd(connection, key => new(() => Install(key)));
        try { await install.Value.ConfigureAwait(false); }
        catch
        {
            Prepared.TryRemove(new KeyValuePair<SshConnection, Lazy<Task>>(connection, install));
            throw;
        }
    }

    private static async Task Install(SshConnection connection)
    {
        var root = Path.Combine(AppContext.BaseDirectory, "RemoteSession");
        var files = Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories)
            .ToDictionary(file => Path.GetRelativePath(root, file).Replace('\\', '/'),
                file => Convert.ToBase64String(File.ReadAllBytes(file)), StringComparer.Ordinal);
        foreach (var agent in new[] { "codex", "claude", "agy" })
        {
            files[$"bin/mimpli-{agent}"] = files[$"bin/{agent}"];
            files[$"bin/termish-{agent}"] = files[$"bin/{agent}"];
        }
        var setup = "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; " +
            "command -v tmux >/dev/null || { echo 'Install tmux on this machine to use persistent sessions.' >&2; exit 1; }; " +
            Posix.Command(["python3", "-c", InstallScript]);
        await CommandRunner.Run(new(ExecutionLocation.SshExe, [.. connection.Arguments(false), setup]),
            JsonSerializer.SerializeToUtf8Bytes(files)).ConfigureAwait(false);
    }

    internal static Task Close(ExecutionLocation location, IReadOnlyList<SshConnection> connections, IEnumerable<Guid> panes)
    {
        var ids = panes.Select(id => id.ToString()).ToArray();
        if (ids.Length == 0 || location.Kind != HostKind.Ssh) return Task.CompletedTask;
        var connection = location.Connection(connections);
        var script = "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; " +
            "for id do tmux -L termish kill-session -t \"termish-$id\" 2>/dev/null || true; " +
            "rm -f \"$HOME/.local/state/termish/$id.osc\"; done";
        return CommandRunner.Run(new(ExecutionLocation.SshExe, [.. connection.Arguments(false),
            Posix.Command(["/bin/sh", "-c", script, "mimpli", .. ids])]));
    }

    internal static async Task<Dictionary<Guid, string>> Directories(ExecutionLocation location, IReadOnlyList<SshConnection> connections,
        IEnumerable<Guid> panes)
    {
        const string script = """
            import json, os, subprocess, sys
            found = {}
            for pane in sys.argv[1:]:
                result = subprocess.run(['tmux','-L','termish','display-message','-p','-t','termish-'+pane,'#{pane_current_path}'],
                                        stdin=subprocess.DEVNULL, capture_output=True, text=True)
                if result.returncode: continue
                value = result.stdout.rstrip('\n')
                if value.startswith('/') and os.path.isdir(value): found[pane] = value
            print(json.dumps(found))
            """;
        var home = location with { Directory = "~" };
        var output = await CommandRunner.Run(home.Command(connections, "python3", ["-c", script, .. panes.Select(pane => pane.ToString())]),
            seconds: 5).ConfigureAwait(false);
        return JsonSerializer.Deserialize<Dictionary<Guid, string>>(output, WorkspaceStore.Json) ?? [];
    }
}
