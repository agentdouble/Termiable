using System.Collections.Concurrent;
using System.IO;
using System.Text.Json;
using Termiable.Core.Execution;

namespace Termiable.Core.Workspace;

public static class SshSessions
{
    private static readonly ConcurrentDictionary<string, Task> InFlightPrepare = new(StringComparer.Ordinal);
    private static readonly ConcurrentDictionary<string, DateTimeOffset> PreparedAt = new(StringComparer.Ordinal);
    private static readonly ConcurrentDictionary<string, RemoteHostPlatform> DetectedPlatforms = new(StringComparer.Ordinal);

    public static bool IsWindowsHost(SshConnection connection)
    {
        if (connection.Platform == RemoteHostPlatform.Windows)
            return true;
        if (connection.Platform == RemoteHostPlatform.Posix)
            return false;
        if (DetectedPlatforms.TryGetValue(Key(connection), out var detected))
            return detected == RemoteHostPlatform.Windows;
        return connection.LooksLikeWindows;
    }

    public static async Task<(RemoteHostPlatform Platform, string HostName)> ProbeAsync(
        SshConnection connection,
        CancellationToken cancellation = default)
    {
        var key = Key(connection);
        if (connection.Platform == RemoteHostPlatform.Windows)
        {
            var winOut = await CommandRunner.Execute(
                new(ExecutionLocation.SshExe, [.. connection.Arguments(false), WindowsRemoteShell.ProbeCommand()]),
                seconds: 12,
                cancellation: cancellation).ConfigureAwait(false);
            if (winOut.ExitCode != 0)
            {
                var err = WindowsRemoteShell.CleanStderr(winOut.StderrText);
                throw new InvalidOperationException(string.IsNullOrWhiteSpace(err) ? "Connexion SSH Windows échouée." : err);
            }
            DetectedPlatforms[key] = RemoteHostPlatform.Windows;
            return (RemoteHostPlatform.Windows, winOut.StdoutText.Trim());
        }

        if (connection.Platform != RemoteHostPlatform.Windows)
        {
            var posix = await CommandRunner.Execute(
                new(ExecutionLocation.SshExe, [.. connection.Arguments(false), "uname -s && hostname"]),
                seconds: 12,
                cancellation: cancellation).ConfigureAwait(false);
            if (posix.ExitCode == 0)
            {
                var lines = posix.StdoutText.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
                if (lines.Length > 0 && !lines[0].Contains("Windows", StringComparison.OrdinalIgnoreCase))
                {
                    DetectedPlatforms[key] = RemoteHostPlatform.Posix;
                    return (RemoteHostPlatform.Posix, lines.Length > 1 ? lines[1] : lines[0]);
                }
            }
            if (connection.Platform == RemoteHostPlatform.Posix)
            {
                var msg = posix.StderrText.Trim();
                throw new InvalidOperationException(string.IsNullOrWhiteSpace(msg) ? "Connexion SSH POSIX échouée." : msg);
            }
        }

        var winProbe = await CommandRunner.Execute(
            new(ExecutionLocation.SshExe, [.. connection.Arguments(false), WindowsRemoteShell.ProbeCommand()]),
            seconds: 12,
            cancellation: cancellation).ConfigureAwait(false);
        if (winProbe.ExitCode == 0)
        {
            DetectedPlatforms[key] = RemoteHostPlatform.Windows;
            return (RemoteHostPlatform.Windows, winProbe.StdoutText.Trim());
        }

        var cleanedErr = WindowsRemoteShell.CleanStderr(winProbe.StderrText);
        throw new InvalidOperationException(string.IsNullOrWhiteSpace(cleanedErr) ? "Impossible de joindre l'hôte SSH." : cleanedErr);
    }

    private const string InstallScript = """
        import base64, json, os, sys, tempfile
        root = os.path.expanduser('~/.local/share/termish/ssh-v1')
        os.makedirs(root, mode=0o700, exist_ok=True)
        for name, encoded in json.load(sys.stdin).items():
            path = os.path.join(root, name)
            os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
            data = base64.b64decode(encoded)
            mode = 0o700 if (name.endswith('.sh') or name.endswith('.py') or '/bin/' in ('/' + name)) else 0o600
            if os.path.isfile(path):
                with open(path, 'rb') as f:
                    if f.read() == data:
                        try: os.chmod(path, mode)
                        except OSError: pass
                        continue
            fd, temporary = tempfile.mkstemp(dir=os.path.dirname(path))
            try:
                with os.fdopen(fd, 'wb') as f: f.write(data)
                os.chmod(temporary, mode)
                os.replace(temporary, path)
            finally:
                if os.path.exists(temporary): os.unlink(temporary)
        """;

    private static string Key(SshConnection c) => $"{c.Id}:{c.User}@{c.Host}:{c.Port}:{c.IdentityFile}";

    public static void InvalidatePrepared(SshConnection? connection = null)
    {
        if (connection is null)
        {
            PreparedAt.Clear();
            DetectedPlatforms.Clear();
        }
        else
        {
            PreparedAt.TryRemove(Key(connection), out _);
            DetectedPlatforms.TryRemove(Key(connection), out _);
        }
    }

    public static async Task Prepare(SshConnection connection, bool force = false)
    {
        var key = Key(connection);
        if (!force && PreparedAt.TryGetValue(key, out var timestamp) &&
            DateTimeOffset.UtcNow - timestamp < TimeSpan.FromMinutes(30))
        {
            return;
        }

        var task = InFlightPrepare.GetOrAdd(key, _ => InstallAndRecord(connection, key));
        try
        {
            await task.ConfigureAwait(false);
        }
        finally
        {
            InFlightPrepare.TryRemove(new KeyValuePair<string, Task>(key, task));
        }
    }

    private static async Task InstallAndRecord(SshConnection connection, string key)
    {
        if (connection.Platform == RemoteHostPlatform.Auto && !DetectedPlatforms.ContainsKey(key))
        {
            try { await ProbeAsync(connection).ConfigureAwait(false); }
            catch { /* fall through to install attempt */ }
        }

        if (IsWindowsHost(connection))
        {
            var res = await CommandRunner.Execute(
                new(ExecutionLocation.SshExe, [.. connection.Arguments(false), WindowsRemoteShell.PrepareCommand()]),
                seconds: 12).ConfigureAwait(false);
            if (res.ExitCode != 0)
            {
                var err = WindowsRemoteShell.CleanStderr(res.StderrText);
                throw new InvalidOperationException(string.IsNullOrWhiteSpace(err) ? "SSH Windows prepare failed." : err);
            }
            PreparedAt[key] = DateTimeOffset.UtcNow;
            return;
        }

        await Install(connection).ConfigureAwait(false);
        PreparedAt[key] = DateTimeOffset.UtcNow;
    }

    public static string LocateRemoteSessionAssets()
    {
        var bundled = Path.Combine(AppContext.BaseDirectory, "RemoteSession");
        if (Directory.Exists(bundled)) return bundled;

        var dir = AppContext.BaseDirectory;
        for (var i = 0; i < 8 && dir is not null; i++, dir = Path.GetDirectoryName(dir))
        {
            var repoScripts = Path.Combine(dir, "scripts", "remote-session");
            if (Directory.Exists(repoScripts)) return repoScripts;
        }
        return bundled;
    }

    private static async Task Install(SshConnection connection)
    {
        var root = LocateRemoteSessionAssets();
        if (!Directory.Exists(root))
            throw new DirectoryNotFoundException($"RemoteSession assets missing at {root}.");

        var files = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var file in Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories))
        {
            var rel = Path.GetRelativePath(root, file).Replace('\\', '/');
            if (rel.Contains("__pycache__", StringComparison.Ordinal) ||
                rel.EndsWith(".pyc", StringComparison.Ordinal) ||
                rel is ".gitignore" or "test_agent.py" or "test_rpc.py")
                continue;
            files[rel] = Convert.ToBase64String(await File.ReadAllBytesAsync(file).ConfigureAwait(false));
        }

        // Also bundle ClaudeCode plugin hooks if located adjacent in repo scripts/claude-code.
        var claudePluginDir = Path.Combine(Path.GetDirectoryName(root) ?? "", "claude-code");
        if (!files.Keys.Any(k => k.StartsWith("ClaudeCode/", StringComparison.Ordinal)) && Directory.Exists(claudePluginDir))
        {
            foreach (var file in Directory.EnumerateFiles(claudePluginDir, "*", SearchOption.AllDirectories))
            {
                var rel = "ClaudeCode/" + Path.GetRelativePath(claudePluginDir, file).Replace('\\', '/');
                files[rel] = Convert.ToBase64String(await File.ReadAllBytesAsync(file).ConfigureAwait(false));
            }
        }

        foreach (var agent in new[] { "codex", "claude", "agy", "opencode", "pi" })
        {
            if (files.TryGetValue($"bin/{agent}", out var payload))
            {
                files[$"bin/mimpli-{agent}"] = payload;
                files[$"bin/termia-{agent}"] = payload;
                files[$"bin/termish-{agent}"] = payload;
            }
        }

        var setup = ExecutionLocation.RemotePathExport +
            "command -v tmux >/dev/null || { echo 'Install tmux on this machine to use persistent sessions.' >&2; exit 1; }; " +
            Posix.Command(["python3", "-c", InstallScript]);
        await CommandRunner.Run(new(ExecutionLocation.SshExe, [.. connection.Arguments(false), setup]),
            JsonSerializer.SerializeToUtf8Bytes(files)).ConfigureAwait(false);
    }

    public static Task Close(ExecutionLocation location, IReadOnlyList<SshConnection> connections, IEnumerable<Guid> panes)
    {
        var ids = panes.Select(id => id.ToString()).ToArray();
        if (ids.Length == 0 || location.Kind != HostKind.Ssh) return Task.CompletedTask;
        var connection = location.Connection(connections);
        if (IsWindowsHost(connection)) return Task.CompletedTask;
        var script = ExecutionLocation.RemotePathExport +
            "for id do tmux -L termish kill-session -t \"=termish-$id\" 2>/dev/null || true; " +
            "rm -f \"$HOME/.local/state/termish/$id.osc\"; done";
        return CommandRunner.Run(new(ExecutionLocation.SshExe, [.. connection.Arguments(false),
            Posix.Command(["/bin/sh", "-c", script, "mimpli", .. ids])]));
    }

    public static async Task<Dictionary<Guid, string>> Directories(
        ExecutionLocation location,
        IReadOnlyList<SshConnection> connections,
        IEnumerable<Guid> panes)
    {
        if (location.Kind == HostKind.Ssh && IsWindowsHost(location.Connection(connections)))
            return [];
        const string script = """
            import json, os, subprocess, sys
            found = {}
            for pane in sys.argv[1:]:
                result = subprocess.run(['tmux','-L','termish','display-message','-p','-t','=termish-'+pane+':0.0','#{pane_current_path}'],
                                        stdin=subprocess.DEVNULL, capture_output=True, text=True)
                if result.returncode: continue
                value = result.stdout.rstrip('\n')
                if value.startswith('/') and os.path.isdir(value): found[pane] = value
            print(json.dumps(found))
            """;
        var home = location with { Directory = "~" };
        var output = await CommandRunner.Run(
            home.Command(connections, "python3", ["-c", script, .. panes.Select(pane => pane.ToString())]),
            seconds: 6).ConfigureAwait(false);
        return JsonSerializer.Deserialize<Dictionary<Guid, string>>(output, WorkspaceStore.Json) ?? [];
    }

    public static async Task<string?> TryGetPaneDirectory(
        ExecutionLocation location,
        IReadOnlyList<SshConnection> connections,
        Guid paneId)
    {
        if (location.Kind != HostKind.Ssh) return null;
        try
        {
            var map = await Directories(location, connections, [paneId]).ConfigureAwait(false);
            return map.TryGetValue(paneId, out var dir) ? dir : null;
        }
        catch
        {
            return null;
        }
    }

    public static async Task<string?> TryGetWslTtyDirectory(ExecutionLocation location, string? ttyDevice)
    {
        if (location.Kind != HostKind.Wsl ||
            string.IsNullOrWhiteSpace(location.Distribution) ||
            string.IsNullOrWhiteSpace(ttyDevice) ||
            !ttyDevice.StartsWith("/dev/pts/", StringComparison.Ordinal))
        {
            return null;
        }

        const string script = """
            import os, sys
            tty = sys.argv[1]
            try:
                rdev = os.stat(tty).st_rdev
            except OSError:
                sys.exit(0)
            best_pid = None
            fallback_pid = None
            for entry in os.listdir('/proc'):
                if not entry.isdigit():
                    continue
                pid = int(entry)
                try:
                    raw = open(f'/proc/{pid}/stat', 'r', encoding='utf-8', errors='replace').read()
                    rparen = raw.rfind(')')
                    if rparen < 0:
                        continue
                    fields = raw[rparen + 2:].split()
                    tty_nr = int(fields[4])
                    tpgid = int(fields[5])
                    pgrp = int(fields[2])
                    if tty_nr != rdev:
                        continue
                    fallback_pid = pid
                    if tpgid > 0 and pgrp == tpgid:
                        best_pid = pid
                except (OSError, ValueError, IndexError):
                    continue
            target = best_pid or fallback_pid
            if target:
                try:
                    cwd = os.readlink(f'/proc/{target}/cwd')
                    if cwd.startswith('/') and os.path.isdir(cwd):
                        print(cwd)
                except OSError:
                    pass
            """;

        try
        {
            var home = location with { Directory = "~" };
            var output = CommandRunner.Decode(
                await CommandRunner.Run(home.Command([], "python3", "-c", script, ttyDevice), seconds: 3).ConfigureAwait(false)).Trim();
            return output.StartsWith('/') ? output : null;
        }
        catch
        {
            return null;
        }
    }
}
