using Termiable.Core.Chatable;
using Termiable.Core.Execution;
using Termiable.Core.Terminal;
using Xunit;
using static Termiable.Core.Chatable.ChatableAgentKind;

namespace Termiable.Core.Tests;

/// <summary>Agents installed inside WSL: how they are found, chosen and started. No WSL is needed.</summary>
public sealed class WslAgentTests : IDisposable
{
    private readonly string home = Directory.CreateTempSubdirectory("termiable-wsl-").FullName;

    public void Dispose()
    {
        // Git makes its objects read-only, and Windows then refuses to delete them.
        if (OperatingSystem.IsWindows())
        {
            foreach (var file in Directory.EnumerateFiles(home, "*", SearchOption.AllDirectories))
                File.SetAttributes(file, FileAttributes.Normal);
        }
        Directory.Delete(home, recursive: true);
    }

    private sealed class Clock : TimeProvider
    {
        internal DateTimeOffset Now = DateTimeOffset.UnixEpoch;
        public override DateTimeOffset GetUtcNow() => Now;
    }

    /// <summary>A PC whose distributions answer <paramref name="agents"/>, and what it was asked.</summary>
    private sealed class FakeWsl(params (string Name, string State, string Agents)[] distributions)
    {
        internal readonly List<string> Asked = [];
        internal readonly Clock Clock = new();
        internal Func<Task> Delay = static () => Task.CompletedTask;
        internal int ExitCode;

        internal WslAgentLocator Locator => field ??= new WslAgentLocator(
            _ => Task.FromResult<IReadOnlyList<WslDistributionInfo>>(
                distributions.Select(static (item, index) => new WslDistributionInfo(item.Name, item.State, 2, index == 0)).ToArray()),
            async (command, _) =>
            {
                Assert.Equal("--distribution", command.Arguments[0]);
                var name = command.Arguments[1];
                lock (Asked) Asked.Add(name);
                await Delay();
                var agents = distributions.Single(item => item.Name == name).Agents;
                return new CommandResult(ExitCode, System.Text.Encoding.UTF8.GetBytes($"termiable-mount:/mnt\n{agents}\n"), []);
            },
            Clock, isSupported: true);
    }

    private static string Has(params string[] paths) =>
        string.Join('\n', paths.Select(static path => $"termiable-agent:{path[(path.LastIndexOf('/') + 1)..]}={path}"));

    private static ExecutionLocation Windows(string directory) => new(HostKind.Local, directory);

    // MARK: Detection

    [Fact]
    public void ReadsTheAgentsAndTheDrivesOfADistribution()
    {
        var probe = WslAgentLocator.Parse("Ubuntu",
            "Bienvenue\r\ntermiable-mount:/windows/\r\ntermiable-agent:claude=/home/u/.local/bin/claude\r\n" +
            "termiable-agent:pi=/home/u/.nvm/versions/node/v24.1.0/bin/pi\ntermiable-agent:codex=relatif\ntermiable-agent:vim=/usr/bin/vim\n");
        Assert.Equal("/windows", probe.MountRoot);
        Assert.Equal([Claude, Pi], probe.Agents.Keys.Order());
        Assert.Equal("/home/u/.local/bin/claude", probe.Agents[Claude]);
        // Drives mounted at the root.
        Assert.Equal("", WslAgentLocator.Parse("Ubuntu", "termiable-mount:\n").MountRoot);
    }

    [Fact]
    public async Task AsksADistributionOnceForEveryAgent()
    {
        var wsl = new FakeWsl(("Ubuntu", "Running", Has("/usr/local/bin/claude", "/usr/local/bin/codex")));
        var release = new TaskCompletionSource();
        wsl.Delay = () => release.Task;
        var searches = CtoAgents.Select(agent => wsl.Locator.FindAsync(agent)).ToArray();
        release.SetResult();
        var found = await Task.WhenAll(searches);
        Assert.Equal([false, true, true, false, false], found.Select(static probe => probe is not null));
        Assert.Equal(["Ubuntu"], wsl.Asked);
    }

    private static readonly ChatableAgentKind[] CtoAgents = [Agy, Claude, Codex, OpenCode, Pi];

    [Fact]
    public async Task LooksAgainSoonerForAnAgentThatWasMissing()
    {
        var wsl = new FakeWsl(("Ubuntu", "Running", Has("/usr/local/bin/claude")));
        await wsl.Locator.FindAsync(Claude);
        wsl.Clock.Now += TimeSpan.FromMinutes(2);
        await wsl.Locator.FindAsync(Claude);
        Assert.Single(wsl.Asked);
        await wsl.Locator.FindAsync(Pi);
        Assert.Equal(2, wsl.Asked.Count);
        wsl.Clock.Now += TimeSpan.FromMinutes(11);
        await wsl.Locator.FindAsync(Claude);
        Assert.Equal(3, wsl.Asked.Count);
    }

    [Fact]
    public async Task DoesNotStartTheOtherDistributionsToLook()
    {
        var wsl = new FakeWsl(("Ubuntu", "Stopped", ""), ("Debian", "Stopped", Has("/usr/bin/pi")), ("Arch", "Running", Has("/usr/bin/opencode")));
        Assert.Null(await wsl.Locator.FindAsync(Pi));
        Assert.Equal("Arch", (await wsl.Locator.FindAsync(OpenCode))!.Distribution);
        Assert.DoesNotContain("Debian", wsl.Asked);
        // Chosen by name, it is asked.
        Assert.NotNull(await wsl.Locator.ProbeAsync("Debian", Pi));
    }

    [Fact]
    public async Task ADistributionThatFailsHasNoAgent()
    {
        var wsl = new FakeWsl(("Ubuntu", "Running", Has("/usr/bin/pi"))) { ExitCode = 1 };
        Assert.Null(await wsl.Locator.FindAsync(Pi));
        Assert.Null(await new WslAgentLocator(isSupported: false).FindAsync(Pi));
        Assert.Null(await wsl.Locator.ProbeAsync("--shutdown"));
    }

    [Fact]
    public async Task StopsWaitingWithoutLosingTheSearch()
    {
        var wsl = new FakeWsl(("Ubuntu", "Running", Has("/usr/bin/pi")));
        var release = new TaskCompletionSource();
        wsl.Delay = () => release.Task;
        using var impatient = new CancellationTokenSource(TimeSpan.FromMilliseconds(30));
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => wsl.Locator.FindAsync(Pi, impatient.Token));
        release.SetResult();
        Assert.NotNull(await wsl.Locator.FindAsync(Pi));
        Assert.Single(wsl.Asked);
    }

    /// <summary>The real script, in a home where each agent is somewhere else.</summary>
    [Fact]
    public async Task TheScriptFindsTheUsualFolders()
    {
        if (OperatingSystem.IsWindows()) return;
        string[] expected =
        [
            Program(".local/bin/claude"), Program(".npm-global/bin/codex"), Program(".opencode/bin/opencode"), Program(".nvm/versions/node/v24.1.0/bin/pi")
        ];
        Directory.CreateDirectory(Path.Combine(home, ".local/bin/agy"));

        var probe = await RunProbe([], "claude", "codex", "opencode", "pi");
        Assert.Equal(expected, new[] { Claude, Codex, OpenCode, Pi }.Select(agent => probe.Agents[agent]));
        Assert.Equal("/mnt", probe.MountRoot);
    }

    [Fact]
    public async Task TheScriptAsksTheLoginShellAndIgnoresWindowsPrograms()
    {
        // getent names the shell of the account there, which this test cannot replace.
        if (OperatingSystem.IsWindows() || File.Exists("/usr/bin/getent")) return;
        Program("tools/opencode");
        var windows = Path.GetDirectoryName(Program("windows/c/npm/codex"))!;
        var shell = Program("shell", $"#!/bin/sh\necho Bonjour\nPATH=\"{home}/tools:$PATH\"\nshift\neval \"$1\"\n");
        Program("fake/wslpath", $"#!/bin/sh\necho '{home}/windows/c/'\n");

        var probe = await RunProbe(
            new() { ["SHELL"] = shell, ["PATH"] = $"{windows}:{home}/fake:/usr/bin:/bin" }, "codex", "opencode");
        Assert.Equal(home + "/windows", probe.MountRoot);
        Assert.Equal([OpenCode], probe.Agents.Keys);
        Assert.Equal(home + "/tools/opencode", probe.Agents[OpenCode]);
    }

    private async Task<WslAgentProbe> RunProbe(Dictionary<string, string?> environment, params string[] agents)
    {
        var arguments = WslAgentLocator.ProbeCommand("Ubuntu").Arguments;
        Assert.Equal(["--distribution", "Ubuntu", "--cd", "~", "--exec", "/bin/sh", "-c"], arguments.Take(7));
        environment["HOME"] = home;
        environment.TryAdd("PATH", "/usr/bin:/bin");
        environment.TryAdd("SHELL", "/bin/sh");
        var result = await CommandRunner.Execute(new ConsoleCommand("/bin/sh", ["-c", arguments[7], "termiable", .. agents], home, environment));
        Assert.Equal("", result.StderrText);
        Assert.Equal(0, result.ExitCode);
        return WslAgentLocator.Parse("Ubuntu", result.StdoutText);
    }

    private string Program(string path, string content = "#!/bin/sh\n")
    {
        var file = Path.Combine(home, path);
        Directory.CreateDirectory(Path.GetDirectoryName(file)!);
        File.WriteAllText(file, content);
        if (!OperatingSystem.IsWindows())
            File.SetUnixFileMode(file, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        return file;
    }

    // MARK: Windows or WSL

    [Fact]
    public async Task WindowsAgentsComeFirst()
    {
        var wsl = new FakeWsl(("Ubuntu", "Running", Has("/usr/bin/claude")));
        var runtime = await ChatableAgentRuntime.ResolveAsync(Claude, Windows(@"C:\Projets"), locator: wsl.Locator, onWindows: static _ => true);
        Assert.Equal(HostKind.Local, runtime.Location.Kind);
        Assert.Empty(wsl.Asked);
    }

    [Fact]
    public async Task AnAgentOnlyInWslWorksOnTheWindowsFolder()
    {
        var wsl = new FakeWsl(("Ubuntu", "Running", Has("/home/u/.opencode/bin/opencode")));
        var runtime = await ChatableAgentRuntime.ResolveAsync(OpenCode, Windows(@"D:\Mes projets\Été"), locator: wsl.Locator, onWindows: static _ => false);
        Assert.Null(runtime.Error);
        Assert.Equal(new ExecutionLocation(HostKind.Wsl, "/mnt/d/Mes projets/Été", "Ubuntu"), runtime.Location);
        Assert.Equal("/home/u/.opencode/bin/opencode", runtime.Executable);
    }

    [Fact]
    public async Task AChosenDistributionWinsOverWindows()
    {
        var wsl = new FakeWsl(("Ubuntu", "Running", Has("/usr/bin/claude")), ("Debian", "Stopped", Has("/opt/claude")));
        var runtime = await ChatableAgentRuntime.ResolveAsync(Claude, Windows(@"C:\"), "Debian", wsl.Locator, static _ => true);
        Assert.Equal(("Debian", "/mnt/c", "/opt/claude"), (runtime.Location.Distribution, runtime.Location.Directory, runtime.Executable));

        var missing = await ChatableAgentRuntime.ResolveAsync(Pi, Windows(@"C:\"), "Debian", wsl.Locator, static _ => true);
        Assert.Equal("Pi n’est pas installé dans la distribution WSL Debian.", missing.Error);
    }

    [Theory]
    [InlineData(@"\\wsl.localhost\Debian\home\u\app", null, "/home/u/app", null)]
    [InlineData(@"\\wsl.localhost\Debian\home\u\app", "Ubuntu", null, "Ce dossier appartient à la distribution WSL Debian, pas à Ubuntu.")]
    [InlineData(@"\\serveur\partage\app", null, null, @"Pi est installé dans WSL, qui ne voit pas le dossier réseau \\serveur\partage\app.")]
    public async Task FoldersOutsideTheDrives(string directory, string? chosen, string? linux, string? error)
    {
        var wsl = new FakeWsl(("Ubuntu", "Running", Has("/usr/bin/pi")), ("Debian", "Stopped", Has("/usr/bin/pi")));
        var runtime = await ChatableAgentRuntime.ResolveAsync(Pi, Windows(directory), chosen, wsl.Locator, static _ => false);
        Assert.Equal(error, runtime.Error);
        if (linux is not null) Assert.Equal((linux, "Debian"), (runtime.Location.Directory, runtime.Location.Distribution));
    }

    [Fact]
    public async Task AMissingAgentStaysOnWindows()
    {
        var wsl = new FakeWsl(("Ubuntu", "Running", ""));
        var runtime = await ChatableAgentRuntime.ResolveAsync(Pi, Windows(@"C:\x"), locator: wsl.Locator, onWindows: static _ => false);
        Assert.Equal((HostKind.Local, null), (runtime.Location.Kind, runtime.Error));
    }

    // MARK: Paths

    [Theory]
    [InlineData(@"C:\Users\Jérémy\Mon app", "/mnt", "/mnt/c/Users/Jérémy/Mon app")]
    [InlineData(@"\\?\C:\long\chemin", "/mnt", "/mnt/c/long/chemin")]
    [InlineData("d:/code/", "/mnt", "/mnt/d/code")]
    [InlineData(@"C:\code", "", "/c/code")]
    [InlineData(@"C:\", "/windows", "/windows/c")]
    [InlineData(@"\\wsl$\Ubuntu\srv", "/windows", "/srv")]
    [InlineData("~/code", "/windows", "~/code")]
    public void WindowsPathsFollowTheMountPoint(string path, string mount, string expected) =>
        Assert.Equal(expected, WslPaths.ToWslPath(path, mount));

    [Theory]
    [InlineData(@"\\serveur\partage", true)]
    [InlineData("//serveur/partage", true)]
    [InlineData(@"\\wsl.localhost\Ubuntu\home", false)]
    [InlineData(@"\\?\C:\x", false)]
    [InlineData(@"C:\x", false)]
    [InlineData("/home/u", false)]
    public void OnlySharesAreNetworkPaths(string path, bool expected) => Assert.Equal(expected, WslPaths.IsNetworkPath(path));

    // MARK: Turns

    private const string Message = "Ligne 1\n« Ligne 2 » \"guillemets\" 'apostrophes' $HOME `ls` %PATH% & | \\ fin";

    private static ChatableTurnRequest Request(ChatableAgentKind agent, string directory) =>
        new(agent, Message, new(HostKind.Local, directory), [],
            ConversationId: "ses_1", Model: "openai/gpt", Effort: "high",
            ExtraEnvironment: new Dictionary<string, string?>
            {
                ["PATH"] = @"C:\Windows;C:\Program Files",
                ["MIMPLI_CTO_TAB_ID"] = "l'onglet",
                ["MIMPLI_CONTROL_EXE"] = @"C:\Termiable\mimpli-control.exe"
            },
            AdditionalDirectories: [@"D:\Autre projet"]);

    [Theory]
    [InlineData(Agy)]
    [InlineData(Claude)]
    [InlineData(Codex)]
    [InlineData(OpenCode)]
    [InlineData(Pi)]
    public async Task ATurnReachesTheAgentUnchanged(ChatableAgentKind agent)
    {
        if (OperatingSystem.IsWindows()) return;
        var project = Directory.CreateDirectory(Path.Combine(home, "c", "l'app")).FullName;
        var executable = Program($"bin/{agent.ToWireName()}", """
            #!/bin/sh
            printf 'dossier=%s\n' "$PWD"
            printf 'onglet=%s\nexe=%s\nmarque=%s\n' "$MIMPLI_CTO_TAB_ID" "$MIMPLI_CONTROL_EXE" "$TERMIABLE_RUN_ID"
            case "$PATH" in *Windows*) echo 'PATH de Windows' ;; esac
            for a do printf 'argument=[%s]\n' "$a"; done
            printf 'entree=[%s]\n' "$(cat)"
            """);
        var runtime = new ChatableAgentRuntime(new(HostKind.Wsl, @"C:\l'app", "Ubuntu"), executable, home);
        var (command, input) = ChatableAgentClient.BuildWslTurn(Request(agent, @"C:\l'app"), runtime, "abc123");

        Assert.Equal(["--distribution", "Ubuntu", "--exec", "/usr/bin/env"], command.Arguments.Take(4));
        Assert.DoesNotContain(command.Arguments, static argument => argument.Contains("Ligne 1", StringComparison.Ordinal));
        var result = await CommandRunner.Execute(
            new ConsoleCommand(command.Arguments[3], [.. command.Arguments.Skip(4)]), System.Text.Encoding.UTF8.GetBytes(input));
        var output = result.StdoutText;

        Assert.Equal("", result.StderrText);
        Assert.Contains($"dossier={project}\n", output.Replace("/private/", "/"));
        Assert.Contains($"onglet=l'onglet\nexe={home}/c/Termiable/mimpli-control.exe\nmarque=abc123\n", output);
        Assert.DoesNotContain("PATH de Windows", output);
        if (agent is Codex or OpenCode or Pi)
        {
            Assert.EndsWith($"]\nentree=[{Message}]\n", output);
        }
        else
        {
            // Nothing is left to read: an agent waiting for its standard input would never start.
            Assert.EndsWith($"argument=[{Message}]\nentree=[]\n", output);
        }
        if (agent is Agy or Claude) Assert.Contains($"argument=[--add-dir]\nargument=[{home}/d/Autre projet]", output);
    }

    [Fact]
    public void TheStopScriptIsValidShell()
    {
        if (OperatingSystem.IsWindows()) return;
        using var check = System.Diagnostics.Process.Start("/bin/sh", ["-n", "-c", ChatableAgentClient.WslStopScript]);
        check.WaitForExit();
        Assert.Equal(0, check.ExitCode);
    }

    [Fact]
    public async Task StoppingATurnReachesItsProcesses()
    {
        // The processes are found through /proc, as in WSL.
        if (!OperatingSystem.IsLinux()) return;
        System.Diagnostics.Process Start(string id) => System.Diagnostics.Process.Start(
            "/usr/bin/env", [$"TERMIABLE_RUN_ID={id}", "/bin/sh", "-c", "trap '' TERM; sleep 60 & wait; sleep 60"]);
        using var stopped = Start("celui-ci");
        using var other = Start("celui-ci-non");
        try
        {
            await Task.Delay(300);
            await CommandRunner.Run(new("/bin/sh", ["-c", ChatableAgentClient.WslStopScript, "termiable", "TERMIABLE_RUN_ID=celui-ci"]));
            Assert.True(stopped.WaitForExit(2000));
            Assert.False(other.HasExited);
        }
        finally
        {
            other.Kill(entireProcessTree: true);
        }
    }

    [Fact]
    public void ResumingInWslTranslatesTheFolder() => Assert.Equal(
        "cd '/mnt/c/Mon app' && opencode --session 'ses_1'",
        ChatableAgentClient.BuildResumeTerminalCommand("opencode", "ses_1", new ExecutionLocation(HostKind.Wsl, @"C:\Mon app", "Ubuntu")));

    // MARK: Git worktrees

    [Fact]
    public async Task AWorktreeStaysLinkedByARelativePath()
    {
        // Git writes real paths, and the temporary folder of macOS is behind a link.
        var root = OperatingSystem.IsMacOS() ? "/private" + home : home;
        var repository = Directory.CreateDirectory(Path.Combine(root, "depot")).FullName;
        async Task<string> Git(string folder, params string[] arguments) => CommandRunner.Decode(await CommandRunner.Run(new(
            Executable.Find("git"), ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", .. arguments], folder))).Trim();
        await Git(repository, "init", "-q");
        await Git(repository, "commit", "-q", "--allow-empty", "-m", "Départ");
        var worktree = Path.Combine(root, "copies", "depot");
        await Git(repository, "worktree", "add", "-q", "-b", "essai", "--", worktree);
        var nested = Directory.CreateDirectory(Path.Combine(worktree, "src")).FullName;

        GitWorktreeLink.MakeRelative(nested);

        Assert.Equal("gitdir: ../../depot/.git/worktrees/depot\n", File.ReadAllText(Path.Combine(worktree, ".git")));
        Assert.Equal("essai", await Git(nested, "rev-parse", "--abbrev-ref", "HEAD"));
        // The repository itself is left alone.
        GitWorktreeLink.MakeRelative(repository);
        Assert.Equal("", await Git(repository, "status", "--porcelain"));
    }
}
