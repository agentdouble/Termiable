using System.Text;
using Termiable.Core.Agents;
using Termiable.Core.Chatable;
using Termiable.Core.Control;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;
using Xunit;

namespace Termiable.Core.Tests;

public sealed class WslSshCtoTests
{
    [Fact]
    public void ParseVerboseList_HandlesEnglishFrenchUtf16AndFiltersDockerDistros()
    {
        const string verboseEn = """
              NAME                   STATE           VERSION
            * Ubuntu-24.04           Running         2
              Debian                 Stopped         2
              docker-desktop-data    Stopped         2
              docker-desktop         Running         2
            """;

        var en = WslEnvironment.ParseVerboseList(verboseEn);
        Assert.Equal(2, en.Count);
        Assert.Equal("Ubuntu-24.04", en[0].Name);
        Assert.True(en[0].IsDefault);
        Assert.True(en[0].IsRunning);
        Assert.True(en[0].IsWsl2);
        Assert.Equal("Debian", en[1].Name);
        Assert.False(en[1].IsDefault);

        var rawFr = "  NOM                    ÉTAT            VERSION\r\n  Alpine                 Stopped         2\r\n* Ubuntu                 Running         2\r\n";
        var utf16 = Encoding.Unicode.GetBytes(rawFr);
        var decoded = CommandRunner.DecodeWslHostOutput(utf16);
        var fr = WslEnvironment.ParseVerboseList(decoded);
        Assert.Equal(2, fr.Count);
        Assert.Equal("Ubuntu", fr[0].Name);
        Assert.True(fr[0].IsDefault);
        Assert.Equal("Alpine", fr[1].Name);
    }

    [Fact]
    public void ParseWslLists_ReturnsEmptyWhenWslNotInstalled()
    {
        const string frNotInstalled = "Le Sous-système Windows pour Linux n'est pas installé. Vous pouvez effectuer l'installation en exécutant « wsl.exe --install ».\r\nhttps://aka.ms/wslinstall";
        Assert.Empty(WslEnvironment.ParseVerboseList(frNotInstalled));
        Assert.Empty(WslEnvironment.ParseQuietList(frNotInstalled));
    }

    [Theory]
    [InlineData(@"C:\Users\rekta\Projects\My App", "/mnt/c/Users/rekta/Projects/My App")]
    [InlineData(@"D:\", "/mnt/d")]
    [InlineData(@"d:/work/repo/", "/mnt/d/work/repo")]
    [InlineData(@"\\wsl.localhost\Ubuntu-24.04\home\rekta\code", "/home/rekta/code")]
    [InlineData(@"\\wsl$\Ubuntu\var\log\", "/var/log")]
    [InlineData(@"\\wsl.localhost\Ubuntu", "/")]
    [InlineData("~/Projects/app", "~/Projects/app")]
    [InlineData("~", "~")]
    [InlineData("/home/dev/repo/", "/home/dev/repo")]
    public void WslPaths_ToWslPath_TranslatesAllFormats(string input, string expected)
    {
        Assert.Equal(expected, WslPaths.ToWslPath(input));
    }

    [Theory]
    [InlineData("/mnt/c/Users/rekta/Projects", "Ubuntu", @"C:\Users\rekta\Projects")]
    [InlineData("/mnt/d", "Ubuntu", @"D:\")]
    [InlineData("/mnt/e/", "Ubuntu", @"E:\")]
    [InlineData("/home/rekta/app", "Ubuntu-24.04", @"\\wsl.localhost\Ubuntu-24.04\home\rekta\app")]
    [InlineData("/", "Debian", @"\\wsl.localhost\Debian")]
    [InlineData(@"C:\Temp\demo", "Ubuntu", @"C:\Temp\demo")]
    [InlineData("~/Projects", "Ubuntu", null)]
    public void WslPaths_ToWindowsPath_TranslatesBackCleanly(string input, string distro, string? expected)
    {
        Assert.Equal(expected, WslPaths.ToWindowsPath(input, distro));
    }

    [Fact]
    public void ExecutionLocation_WslShell_TranslatesWindowsWorkingDirectory()
    {
        var location = new ExecutionLocation(HostKind.Wsl, @"C:\Users\rekta\Projects\termia", Distribution: "Ubuntu-24.04");
        var cmd = location.Shell([], Guid.NewGuid());
        Assert.Equal(["--distribution", "Ubuntu-24.04", "--cd", "/mnt/c/Users/rekta/Projects/termia"], cmd.Arguments);

        var execCmd = location.Command([], "git", "status");
        Assert.Equal(["--distribution", "Ubuntu-24.04", "--cd", "/mnt/c/Users/rekta/Projects/termia", "--exec", "git", "status"], execCmd.Arguments);
    }

    [Fact]
    public void ChatableCliInvocation_SupportsWslPosixAndAdditionalDirectories()
    {
        var (agyArgs, agyStdin) = ChatableAgentClient.BuildCliInvocation(
            ChatableAgentKind.Agy,
            "Audit WSL",
            "/home/dev/repo",
            conversationId: null,
            hostImagePaths: ["/mnt/c/Temp/shot.png"],
            model: "gemini-4-neon-high",
            effort: "high",
            posixPaths: true,
            additionalDirectories: ["/mnt/c/Users/rekta/Projects/termia"]);

        Assert.Null(agyStdin);
        Assert.Contains("--add-dir", agyArgs);
        Assert.Contains("/mnt/c/Temp", agyArgs);
        Assert.Contains("/mnt/c/Users/rekta/Projects/termia", agyArgs);

        var (codexArgs, codexStdin) = ChatableAgentClient.BuildCliInvocation(
            ChatableAgentKind.Codex,
            "Run tests",
            "~/Projects/app",
            conversationId: null,
            hostImagePaths: [],
            model: null,
            effort: null,
            posixPaths: true);

        Assert.Equal("Run tests", codexStdin);
        Assert.DoesNotContain("-C", codexArgs);
    }

    [Fact]
    public void SshConnection_SupportsPosixAndWindowsOpenSshShells()
    {
        var posixConn = new SshConnection(Guid.NewGuid(), "ovh3", "100.64.0.10", "ubuntu", 22, "", "/home/ubuntu/projets", RemoteHostPlatform.Posix);
        Assert.False(posixConn.LooksLikeWindows);
        var posixLoc = new ExecutionLocation(HostKind.Ssh, "/home/ubuntu/projets/app", ConnectionId: posixConn.Id);
        var posixShell = posixLoc.Shell([posixConn], Guid.NewGuid(), remoteIsWindows: false);
        Assert.Contains(posixShell.Arguments, a => a.Contains("session.sh", StringComparison.Ordinal));

        var winConn = new SshConnection(Guid.NewGuid(), "winbox", "100.110.98.60", "rekta", 22, "", @"C:\Users\rekta\Projects", RemoteHostPlatform.Windows);
        Assert.True(winConn.LooksLikeWindows);
        var winLoc = new ExecutionLocation(HostKind.Ssh, @"C:\Users\rekta\Projects", ConnectionId: winConn.Id);
        var winShell = winLoc.Shell([winConn], Guid.NewGuid(), remoteIsWindows: true);
        Assert.Contains(winShell.Arguments, a => a.Contains("-EncodedCommand", StringComparison.Ordinal));

        var probe = WindowsRemoteShell.ProbeCommand();
        var decoded = WindowsRemoteShell.DecodeEncodedCommand(probe);
        Assert.NotNull(decoded);
        Assert.Contains("COMPUTERNAME", decoded, StringComparison.Ordinal);

        var cleaned = WindowsRemoteShell.CleanStderr("#< CLIXML\n<Objs><S S=\"Error\">Err &amp; warn_x000D__x000A_</S></Objs>");
        Assert.Equal("Err & warn", cleaned);
    }

    [Fact]
    public void CtoOrchestration_ScopeTargetsSettingsArtifactsAndPersistenceWork()
    {
        var wslTarget = new CtoScopeTarget
        {
            HostKind = HostKind.Wsl,
            Distribution = "Ubuntu-24.04",
            Directory = "/mnt/c/Users/rekta/Projects/termia"
        };
        Assert.True(wslTarget.ContainsPath(@"C:\Users\rekta\Projects\termia\Windows"));
        Assert.True(wslTarget.ContainsPath("/mnt/c/Users/rekta/Projects/termia/Platform"));
        Assert.False(wslTarget.ContainsPath("/mnt/c/Users/rekta/Projects/other"));
        Assert.False(wslTarget.ContainsPath("/mnt/c/Users/rekta/Projects/termia/../other"));

        var settings = new CtoWorkerSettings { IsDynamic = true };
        var profiles = settings.ResolveProfiles(ChatableAgentKind.Agy);
        Assert.Equal(4, profiles.Count);
        Assert.Equal(CtoTaskComplexity.Simple, profiles[0].Complexity);
        Assert.Equal(CtoTaskComplexity.Complex, profiles[2].Complexity);
        Assert.Equal(CtoTaskComplexity.Maximal, profiles[3].Complexity);

        var report = """
            Build OK: https://github.com/agentdouble/termia/pull/42
            Capture: `C:\Temp\termiable-windows-cto.png`
            """;
        var artifacts = CtoWorkerArtifactsExtractor.Extract(
            report,
            fileExists: static p => p.EndsWith(".png", StringComparison.OrdinalIgnoreCase));
        Assert.Contains(artifacts.Links, l => l.Title == "PR #42");
        Assert.Single(artifacts.Screenshots);

        Assert.Throws<InvalidOperationException>(() => CtoPeekabooBridge.Validate(["windows", "list"], CtoScreenAccessMode.Off));
        Assert.Throws<InvalidOperationException>(() => CtoPeekabooBridge.Validate(["mouse", "click", "--x", "1", "--y", "1"], CtoScreenAccessMode.ViewOnly));
        CtoPeekabooBridge.Validate(["windows", "list"], CtoScreenAccessMode.ViewOnly);
        CtoPeekabooBridge.Validate(["mouse", "click", "--x", "1", "--y", "1"], CtoScreenAccessMode.Control);

        Assert.Equal(37, ToolSchemas.Control.GetArrayLength());

        var tempDir = Path.Combine(Path.GetTempPath(), "termiable-core-tests-" + Guid.NewGuid().ToString("N"));
        try
        {
            var ws = new WorkspaceState();
            ws.Preferences.WindowsShell = WindowsShellPreference.Cmd;
            ws.Cto.OrchestratorDistribution = "Ubuntu-24.04";
            ws.Cto.DetailedReplies = true;
            ws.Cto.Workers.Add(new CtoWorkerRecord
            {
                Name = "WSL Worker",
                Agent = ChatableAgentKind.Codex,
                HostKind = HostKind.Wsl,
                Distribution = "Ubuntu-24.04",
                Directory = "/home/dev/repo",
                Status = CtoWorkerStatus.Running
            });

            var store = new WorkspaceStore(tempDir);
            store.Save(ws);
            var reloaded = store.Load();
            Assert.Equal(WindowsShellPreference.Cmd, reloaded.Preferences.WindowsShell);
            Assert.Equal("Ubuntu-24.04", reloaded.Cto.OrchestratorDistribution);
            Assert.True(reloaded.Cto.DetailedReplies);
            Assert.Single(reloaded.Cto.Workers);
        }
        finally
        {
            if (Directory.Exists(tempDir))
                Directory.Delete(tempDir, recursive: true);
        }
    }
}
