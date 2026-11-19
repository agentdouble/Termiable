using System.IO;
using Mimpli.Windows.Terminal;

namespace Mimpli.Windows.Workspace;

internal enum HostKind { Windows, Wsl, Ssh }

internal sealed record SshConnection(Guid Id, string Name, string Host, string User, int Port, string IdentityFile, string ProjectsRoot)
{
    internal string[] Arguments(bool interactive)
    {
        if (string.IsNullOrWhiteSpace(Host) || Host.StartsWith('-') ||
            Host.Any(character => !char.IsAsciiLetterOrDigit(character) && !"._-:".Contains(character)) ||
            User.StartsWith('-') || User.Any(character => !char.IsAsciiLetterOrDigit(character) && !"._-".Contains(character)) ||
            Port is < 1 or > 65535)
            throw new InvalidOperationException("Enter a valid SSH host, user and port.");

        List<string> arguments = ["-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3", "-o", "ForwardAgent=no", "-o", "StrictHostKeyChecking=yes",
            "-p", Port.ToString(System.Globalization.CultureInfo.InvariantCulture)];
        if (IdentityFile.Length > 0)
        {
            if (!Path.IsPathFullyQualified(IdentityFile))
                throw new InvalidOperationException("Choose an absolute path for the SSH key.");
            arguments.AddRange(["-o", "IdentitiesOnly=yes", "-i", IdentityFile]);
        }
        arguments.AddRange(interactive ? ["-tt", "-e", "none"] : ["-T", "-o", "BatchMode=yes"]);
        arguments.Add(User.Length == 0 ? Host : $"{User}@{Host}");
        return [.. arguments];
    }
}

internal sealed record ExecutionLocation(HostKind Kind, string Directory, string? Distribution = null, Guid? ConnectionId = null)
{
    private const string RemotePath = "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; ";

    internal static ExecutionLocation Home => new(HostKind.Windows, Environment.GetFolderPath(Environment.SpecialFolder.UserProfile));
    internal static string WslExe => Path.Combine(Environment.SystemDirectory, "wsl.exe");
    internal static string SshExe => Executable.Find("ssh.exe", Path.Combine(Environment.SystemDirectory, "OpenSSH", "ssh.exe"));

    internal string Label(IReadOnlyList<SshConnection> connections) => Kind switch
    {
        HostKind.Windows => "Windows",
        HostKind.Wsl => Distribution ?? "WSL",
        HostKind.Ssh => Connection(connections).Name,
        _ => throw new InvalidOperationException()
    };

    internal string Name => Kind == HostKind.Windows
        ? Path.GetFileName(Path.TrimEndingDirectorySeparator(Directory))
        : Directory.TrimEnd('/').Split('/').LastOrDefault() ?? "";

    internal string Combine(string name) => Kind == HostKind.Windows
        ? Path.Combine(Directory, name)
        : Directory.TrimEnd('/') + "/" + name;

    internal ConsoleCommand Shell(IReadOnlyList<SshConnection> connections, Guid paneId, Guid? resume)
    {
        if (Kind == HostKind.Ssh)
            return new(SshExe, [.. Connection(connections).Arguments(true),
                RemotePath + "exec /bin/sh \"$HOME/.local/share/termish/ssh-v1/session.sh\" " +
                Posix.Command([paneId.ToString(), Directory])]);

        if (Kind == HostKind.Wsl)
        {
            List<string> args = [.. WslArguments()];
            if (resume is Guid thread)
                args.AddRange(["--exec", "/bin/sh", "-c",
                    "exec \"${SHELL:-/bin/sh}\" -ilc " +
                    Posix.Quote(Posix.Command(["codex", "resume", thread.ToString(), "--cd", Directory]) +
                        "; exec \"${SHELL:-/bin/sh}\" -l")]);
            return new(WslExe, args);
        }

        var powershell = Executable.Find("pwsh.exe", Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe"));
        List<string> shellArgs = ["-NoLogo", "-NoExit"];
        if (resume is Guid id)
            shellArgs.AddRange(["-Command", $"codex resume '{id}' --cd '{Directory.Replace("'", "''")}'"]);
        return new(powershell, shellArgs, Directory);
    }

    internal ConsoleCommand Command(IReadOnlyList<SshConnection> connections, string executable, params string[] arguments)
    {
        return Kind switch
        {
            HostKind.Windows => new(Executable.Find(executable), arguments, Directory),
            HostKind.Wsl => new(WslExe, [.. WslArguments(), "--exec", executable, .. arguments]),
            HostKind.Ssh => new(SshExe, [.. Connection(connections).Arguments(false),
                RemotePath + "cd " + Posix.Path(Directory) + " && exec " + Posix.Command([executable, .. arguments])]),
            _ => throw new InvalidOperationException()
        };
    }

    internal SshConnection Connection(IReadOnlyList<SshConnection> connections) =>
        connections.FirstOrDefault(connection => connection.Id == ConnectionId) ??
        throw new InvalidOperationException("The SSH connection is missing.");

    private string[] WslArguments()
    {
        if (string.IsNullOrWhiteSpace(Distribution) || Distribution.StartsWith('-') || Distribution.Contains('\0'))
            throw new InvalidOperationException("Select a WSL distribution.");
        if (Directory != "~" && !Directory.StartsWith('/'))
            throw new InvalidOperationException("Enter an absolute Linux path.");
        return ["--distribution", Distribution, "--cd", Directory];
    }
}

internal static class Posix
{
    internal static string Quote(string value) => "'" + value.Replace("'", "'\\''") + "'";
    internal static string Command(IEnumerable<string> arguments) => string.Join(' ', arguments.Select(Quote));
    internal static string Path(string path) => path == "~" ? "\"$HOME\"" :
        path.StartsWith("~/", StringComparison.Ordinal) ? "\"$HOME\"/" + Quote(path[2..]) : Quote(path);
}

internal static class Executable
{
    internal static string Find(string name, string? fallback = null)
    {
        if (Path.IsPathFullyQualified(name)) return name;
        if (!Path.HasExtension(name)) name += ".exe";
        foreach (var directory in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator))
        {
            var path = directory.Trim('"');
            if (!Path.IsPathFullyQualified(path)) continue;
            var candidate = Path.Combine(path, name);
            if (File.Exists(candidate)) return candidate;
        }
        if (fallback is not null && File.Exists(fallback)) return fallback;
        throw new FileNotFoundException($"{name} is unavailable. Install it or add it to PATH.");
    }
}
