using System.Globalization;
using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;
using Termiable.Core.Identity;
using Termiable.Core.Terminal;

namespace Termiable.Core.Execution;

[JsonConverter(typeof(HostKindJsonConverter))]
public enum HostKind
{
    Local,
    /// <summary>Backward-compatible C# alias for local Windows/host checks.</summary>
    Windows = Local,
    Wsl,
    Ssh
}

public sealed class HostKindJsonConverter : JsonConverter<HostKind>
{
    public override HostKind Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        var value = reader.GetString()?.Trim().ToLowerInvariant();
        return value switch
        {
            "wsl" => HostKind.Wsl,
            "ssh" => HostKind.Ssh,
            _ => HostKind.Local
        };
    }

    public override void Write(Utf8JsonWriter writer, HostKind value, JsonSerializerOptions options)
    {
        writer.WriteStringValue(value switch
        {
            HostKind.Wsl => "wsl",
            HostKind.Ssh => "ssh",
            _ => OperatingSystem.IsWindows() ? "windows" : "local"
        });
    }
}

[JsonConverter(typeof(JsonStringEnumConverter<RemoteHostPlatform>))]
public enum RemoteHostPlatform
{
    Auto,
    Posix,
    Windows
}

[JsonConverter(typeof(JsonStringEnumConverter<WindowsShellPreference>))]
public enum WindowsShellPreference
{
    Auto,
    Pwsh,
    PowerShell,
    Cmd
}

public sealed record SshConnection(
    Guid Id,
    string Name,
    string Host,
    string User,
    int Port,
    string IdentityFile,
    string ProjectsRoot,
    RemoteHostPlatform Platform = RemoteHostPlatform.Auto)
{
    [JsonIgnore]
    public bool LooksLikeWindows =>
        Platform == RemoteHostPlatform.Windows ||
        (Platform == RemoteHostPlatform.Auto && WindowsRemoteShell.LooksLikeWindowsPath(ProjectsRoot));

    public string[] Arguments(bool interactive)
    {
        if (string.IsNullOrWhiteSpace(Host) || Host.StartsWith('-') ||
            Host.Any(character => !char.IsAsciiLetterOrDigit(character) && !"._-:".Contains(character)) ||
            User.StartsWith('-') || User.Any(character => !char.IsAsciiLetterOrDigit(character) && !"._-".Contains(character)) ||
            Port is < 1 or > 65535)
            throw new InvalidOperationException("Enter a valid SSH host, user and port.");

        List<string> arguments =
        [
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=5",
            "-o", "ServerAliveCountMax=3",
            "-o", "ForwardAgent=no",
            "-o", "StrictHostKeyChecking=yes",
            "-p", Port.ToString(CultureInfo.InvariantCulture)
        ];
        if (IdentityFile.Length > 0)
        {
            var expanded = AppChannel.ExpandHome(IdentityFile);
            if (!Path.IsPathFullyQualified(expanded))
                throw new InvalidOperationException("Choose an absolute path for the SSH key.");
            arguments.AddRange(["-o", "IdentitiesOnly=yes", "-i", expanded]);
        }
        arguments.AddRange(interactive ? ["-tt", "-e", "none"] : ["-T", "-o", "BatchMode=yes"]);
        arguments.Add(User.Length == 0 ? Host : $"{User}@{Host}");
        return [.. arguments];
    }
}

public sealed record ExecutionLocation(
    HostKind Kind,
    string Directory,
    string? Distribution = null,
    Guid? ConnectionId = null)
{
    public const string RemotePathExport = "export PATH=\"$HOME/.local/bin:$HOME/.opencode/bin:$HOME/.bun/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; ";

    public static ExecutionLocation Home =>
        new(HostKind.Local, Environment.GetFolderPath(Environment.SpecialFolder.UserProfile));

    public static string WslExe =>
        OperatingSystem.IsWindows() ? Path.Combine(Environment.SystemDirectory, "wsl.exe") : "wsl.exe";

    public static string SshExe =>
        OperatingSystem.IsWindows()
            ? Executable.Find("ssh.exe", Path.Combine(Environment.SystemDirectory, "OpenSSH", "ssh.exe"))
            : Executable.Find("ssh", "/usr/bin/ssh");

    [JsonIgnore]
    public bool UsesWindowsPaths => Kind == HostKind.Local && OperatingSystem.IsWindows();

    [JsonIgnore]
    public bool IsPosixLocal => Kind == HostKind.Local && !OperatingSystem.IsWindows();

    public string Label(IReadOnlyList<SshConnection> connections) => Kind switch
    {
        HostKind.Local => OperatingSystem.IsWindows() ? "Windows" : "This Linux PC",
        HostKind.Wsl => Distribution ?? "WSL",
        HostKind.Ssh => connections.FirstOrDefault(c => c.Id == ConnectionId)?.Name ?? "SSH",
        _ => "Local"
    };

    [JsonIgnore]
    public string Name => UsesWindowsPaths
        ? Path.GetFileName(Path.TrimEndingDirectorySeparator(Directory))
        : Directory.TrimEnd('/').Split('/').LastOrDefault() ?? "";

    public string Combine(string name)
    {
        if (UsesWindowsPaths)
            return Path.Combine(Directory, name);
        var baseDir = Directory == "/" ? "" : Directory.TrimEnd('/');
        return baseDir + "/" + name.TrimStart('/');
    }

    public ConsoleCommand Shell(
        IReadOnlyList<SshConnection> connections,
        Guid paneId,
        string? resumeAgent = null,
        string? resumeId = null,
        WindowsShellPreference shellPreference = WindowsShellPreference.Auto,
        bool? remoteIsWindows = null)
    {
        if (Kind == HostKind.Ssh)
        {
            var connection = Connection(connections);
            var isWindowsRemote = remoteIsWindows ?? connection.LooksLikeWindows;
            if (isWindowsRemote)
            {
                return new(SshExe,
                [
                    .. connection.Arguments(true),
                    WindowsRemoteShell.InteractiveTerminalCommand(Directory)
                ]);
            }
            return new(SshExe,
            [
                .. connection.Arguments(true),
                RemotePathExport + "exec /bin/sh \"$HOME/.local/share/termish/ssh-v1/session.sh\" " +
                Posix.Command([paneId.ToString(), Directory])
            ]);
        }

        if (Kind == HostKind.Wsl)
        {
            List<string> args = [.. WslArguments()];
            return new(WslExe, args);
        }

        if (OperatingSystem.IsWindows())
        {
            var workDir = AppChannel.ExpandHome(Directory);
            var winPowerShell = Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe");
            var cmdExe = Path.Combine(Environment.SystemDirectory, "cmd.exe");

            return shellPreference switch
            {
                WindowsShellPreference.Cmd => new(cmdExe, ["/K"], workDir),
                WindowsShellPreference.PowerShell => new(winPowerShell, ["-NoLogo", "-NoExit"], workDir),
                WindowsShellPreference.Pwsh => new(Executable.Find("pwsh.exe", winPowerShell), ["-NoLogo", "-NoExit"], workDir),
                _ => new(Executable.Find("pwsh.exe", winPowerShell), ["-NoLogo", "-NoExit"], workDir)
            };
        }

        var userShell = ResolvePosixUserShell();
        return new(userShell, ["-l"], AppChannel.ExpandHome(Directory));
    }

    public ConsoleCommand Command(IReadOnlyList<SshConnection> connections, string executable, params string[] arguments)
    {
        return Kind switch
        {
            HostKind.Local => new(Executable.Find(executable), arguments, AppChannel.ExpandHome(Directory)),
            HostKind.Wsl => new(WslExe, [.. WslArguments(), "--exec", executable, .. arguments]),
            HostKind.Ssh => new(SshExe,
            [
                .. Connection(connections).Arguments(false),
                RemotePathExport + "cd " + Posix.Path(Directory) + " && exec " + Posix.Command([executable, .. arguments])
            ]),
            _ => throw new InvalidOperationException()
        };
    }

    public SshConnection Connection(IReadOnlyList<SshConnection> connections) =>
        connections.FirstOrDefault(connection => connection.Id == ConnectionId) ??
        throw new InvalidOperationException("The SSH connection is missing.");

    public static string ResolvePosixUserShell()
    {
        var envShell = Environment.GetEnvironmentVariable("SHELL");
        if (!string.IsNullOrWhiteSpace(envShell) && File.Exists(envShell))
            return envShell;
        try
        {
            var user = Environment.UserName;
            if (!string.IsNullOrEmpty(user) && File.Exists("/etc/passwd"))
            {
                foreach (var line in File.ReadLines("/etc/passwd"))
                {
                    if (!line.StartsWith(user + ":", StringComparison.Ordinal)) continue;
                    var fields = line.Split(':');
                    if (fields.Length >= 7 && File.Exists(fields[6]))
                        return fields[6];
                }
            }
        }
        catch
        {
            // Fallback below.
        }
        if (File.Exists("/bin/zsh")) return "/bin/zsh";
        if (File.Exists("/bin/bash")) return "/bin/bash";
        return "/bin/sh";
    }

    private string[] WslArguments()
    {
        if (string.IsNullOrWhiteSpace(Distribution) || Distribution.StartsWith('-') || Distribution.Contains('\0'))
            throw new InvalidOperationException("Select a WSL distribution.");
        var wslDirectory = WslPaths.ResolveWslDirectory(Directory);
        return ["--distribution", Distribution, "--cd", wslDirectory];
    }
}

public static class Posix
{
    public static string Quote(string value) => "'" + value.Replace("'", "'\\''") + "'";
    public static string Command(IEnumerable<string> arguments) => string.Join(' ', arguments.Select(Quote));
    public static string Path(string path) => path == "~" ? "\"$HOME\"" :
        path.StartsWith("~/", StringComparison.Ordinal) ? "\"$HOME\"/" + Quote(path[2..]) : Quote(path);
}

public static class Executable
{
    public static string? TryFind(string name, string? fallback = null, string? skipDirectory = null)
    {
        if (string.IsNullOrWhiteSpace(name)) return null;
        if (Path.IsPathFullyQualified(name))
            return File.Exists(name) ? name : null;

        var candidates = CandidateNames(name);
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var searchDirs = new List<string>();
        foreach (var entry in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator))
        {
            var trimmed = entry.Trim().Trim('"');
            if (Path.IsPathFullyQualified(trimmed))
                searchDirs.Add(trimmed);
        }
        if (!string.IsNullOrEmpty(home))
        {
            searchDirs.Add(Path.Combine(home, ".local", "bin"));
            searchDirs.Add(Path.Combine(home, ".cargo", "bin"));
            searchDirs.Add(Path.Combine(home, ".opencode", "bin"));
            if (OperatingSystem.IsWindows())
                searchDirs.Add(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "npm"));
            else
            {
                searchDirs.Add("/opt/homebrew/bin");
                searchDirs.Add("/usr/local/bin");
                searchDirs.Add("/usr/bin");
                searchDirs.Add("/bin");
            }
        }

        var normalizedSkip = string.IsNullOrWhiteSpace(skipDirectory) ? null : Path.TrimEndingDirectorySeparator(Path.GetFullPath(skipDirectory));
        foreach (var dir in searchDirs)
        {
            if (normalizedSkip is not null &&
                string.Equals(Path.TrimEndingDirectorySeparator(dir), normalizedSkip,
                    OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal))
            {
                continue;
            }
            foreach (var candidateName in candidates)
            {
                var full = Path.Combine(dir, candidateName);
                if (File.Exists(full)) return full;
            }
        }

        if (fallback is not null && File.Exists(fallback))
            return fallback;
        return null;
    }

    public static string Find(string name, string? fallback = null, string? skipDirectory = null) =>
        TryFind(name, fallback, skipDirectory) ??
        throw new FileNotFoundException($"{name} is unavailable. Install it or add it to PATH.");

    private static string[] CandidateNames(string name)
    {
        if (!OperatingSystem.IsWindows())
        {
            return name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)
                ? [name[..^4], name]
                : [name];
        }
        if (Path.HasExtension(name))
            return [name];
        return [name + ".exe", name + ".cmd", name + ".bat", name];
    }
}
