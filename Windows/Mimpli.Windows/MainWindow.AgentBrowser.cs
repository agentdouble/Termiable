using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Windows;
using System.Windows.Input;
using Mimpli.Windows.Browser;
using Termiable.Core.Agents;
using Termiable.Core.Control;
using Termiable.Core.Execution;
using Termiable.Core.Terminal;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

internal sealed partial class MainWindow
{
    private readonly Dictionary<Guid, string> browserTokens = [];

    private ConsoleCommand ConfigureTerminal(ExecutionLocation location, PaneState pane, ConsoleCommand command)
    {
        if (location.Kind == HostKind.Ssh)
            return command;

        var saved = pane.EffectiveConversation;
        var environment = new Dictionary<string, string?>(StringComparer.Ordinal)
        {
            ["MIMPLI_PANE_ID"] = pane.Id.ToString("D"),
            ["TERM_PROGRAM"] = "Termiable",
            ["COLORTERM"] = "truecolor",
            ["MIMPLI_BROWSER_TOKEN"] = "",
            ["MIMPLI_AGY_BROWSER_DIR"] = "",
            ["MIMPLI_PI_BROWSER_EXT"] = "",
            ["MIMPLI_RESUME_AGENT"] = saved?.Agent ?? "",
            ["MIMPLI_RESUME_ID"] = saved?.Id ?? "",
            ["MIMPLI_RESUME_THREAD"] = pane.CodexThread?.ToString() ?? ""
        };

        var shellRoot = ResolveShellRootDirectory();
        environment["MIMPLI_SHELL_ROOT"] = shellRoot;
        browserTokens.Remove(pane.Id);

        var isWsl = location.Kind == HostKind.Wsl;

        if (control is not null)
        {
            var controlExe = control.Address.Executable ?? ControlServer.ResolveControlExecutable();
            environment["MIMPLI_CONTROL_EXE"] = controlExe;
            environment["MIMPLI_CONTROL_CONFIG"] = control.Registration;

            if (state.Preferences.AgentBrowser)
            {
                var token = Convert.ToHexStringLower(RandomNumberGenerator.GetBytes(32));
                browserTokens[pane.Id] = token;
                environment["MIMPLI_BROWSER_TOKEN"] = token;

                try
                {
                    var paneFiles = BrowserAgentLaunch.PreparePane(
                        profileDir: store.DirectoryPath,
                        paneId: pane.Id,
                        controlExecutable: controlExe,
                        accessConfigPath: control.Registration,
                        browserToken: token,
                        forWsl: isWsl);
                    environment["MIMPLI_AGY_BROWSER_DIR"] = paneFiles.ShellAgyWorkspaceDir;
                    environment["MIMPLI_PI_BROWSER_EXT"] = paneFiles.ShellPiExtensionPath;
                }
                catch
                {
                    // Continue launching terminal even if MCP helper directory write fails.
                }
            }
            else
            {
                BrowserAgentLaunch.CleanupPane(store.DirectoryPath, pane.Id);
            }
        }

        if (isWsl)
        {
            if (skillInstaller is not null)
                _ = skillInstaller.EnrollAsync(location);

            var wslDir = WslPaths.ResolveWslDirectory(location.Directory);
            environment["WSLENV"] = BuildWslEnvironmentVar(environment.Keys);
            return command with
            {
                Arguments =
                [
                    "--distribution", location.Distribution!,
                    "--cd", wslDir,
                    "--exec", "/bin/sh", "-c",
                    "exec /bin/sh \"$MIMPLI_SHELL_ROOT/wsl-run.sh\""
                ],
                Environment = environment
            };
        }

        var isCmd = Path.GetFileName(command.Executable).Equals("cmd.exe", StringComparison.OrdinalIgnoreCase);
        if (isCmd)
            return command with { Environment = environment };

        var psScriptPath = Path.Combine(shellRoot, "mimpli.ps1");
        if (File.Exists(psScriptPath))
            return ConfigurePowerShellCommand(command, environment, psScriptPath);

        return command with { Environment = environment };
    }

    internal static ConsoleCommand ConfigurePowerShellCommand(
        ConsoleCommand command,
        Dictionary<string, string?> environment,
        string psScriptPath)
    {
        environment["MIMPLI_SHELL_SCRIPT"] = psScriptPath;
        const string bootstrap =
            "if ($env:MIMPLI_SHELL_SCRIPT -and (Test-Path -LiteralPath $env:MIMPLI_SHELL_SCRIPT)) { " +
            "try { . $env:MIMPLI_SHELL_SCRIPT } " +
            "catch { try { . ([scriptblock]::Create([IO.File]::ReadAllText($env:MIMPLI_SHELL_SCRIPT))) } catch {} } }";
        var encodedBootstrap = Convert.ToBase64String(Encoding.Unicode.GetBytes(bootstrap));
        return command with
        {
            Arguments = ["-NoLogo", "-NoExit", "-ExecutionPolicy", "Bypass", "-EncodedCommand", encodedBootstrap],
            Environment = environment
        };
    }

    internal static string ResolveShellRootDirectory()
    {
        var bundled = Path.Combine(AppContext.BaseDirectory, "Shell");
        if (Directory.Exists(bundled))
            return bundled;

        var dir = AppContext.BaseDirectory;
        for (var i = 0; i < 8 && dir is not null; i++, dir = Path.GetDirectoryName(dir))
        {
            var repoShell = Path.Combine(dir, "scripts", "windows-shell");
            if (Directory.Exists(repoShell))
                return repoShell;
        }
        return bundled;
    }

    private static string BuildWslEnvironmentVar(IEnumerable<string> keys)
    {
        var keyList = keys.ToArray();
        var existing = (Environment.GetEnvironmentVariable("WSLENV") ?? "")
            .Split(':', StringSplitOptions.RemoveEmptyEntries)
            .Where(pair => !keyList.Contains(pair.Split('/')[0], StringComparer.OrdinalIgnoreCase));

        // MIMPLI_CONTROL_EXE and MIMPLI_SHELL_ROOT are Windows paths that WSL shells must resolve as /mnt/<drive>/... via /p.
        // MIMPLI_CONTROL_CONFIG is consumed by Win32 Mimpli.Control.exe (which also accepts /mnt/<drive>/... via NormalizeConfigPath).
        var routed = keyList.Select(static key =>
            key is "MIMPLI_CONTROL_EXE" or "MIMPLI_SHELL_ROOT"
                ? key + "/p"
                : key);

        return string.Join(':', existing.Concat(routed));
    }

    private static bool ConstantTimeTokenMatches(string? left, string? right)
    {
        if (string.IsNullOrEmpty(left) || string.IsNullOrEmpty(right))
            return false;
        var a = Encoding.UTF8.GetBytes(left);
        var b = Encoding.UTF8.GetBytes(right);
        return a.Length == b.Length && CryptographicOperations.FixedTimeEquals(a, b);
    }

    private async Task<object> BrowserControl(Guid owner, ControlRequest request, CancellationToken cancellation)
    {
        ToolSchemas.Validate(ToolSchemas.Browser, request.Tool, request.Arguments);

        void VerifyOwner()
        {
            cancellation.ThrowIfCancellationRequested();
            if (!state.Preferences.AgentBrowser ||
                !browserTokens.TryGetValue(owner, out var currentToken) ||
                !ConstantTimeTokenMatches(request.Token, currentToken) ||
                panes.GetValueOrDefault(owner)?.Running != true)
            {
                throw new InvalidOperationException("The agent browser connection has been revoked.");
            }
        }

        VerifyOwner();
        var (session, ownerTab, _) = FindPane(owner);
        if (session.Location.Kind == HostKind.Ssh)
            throw new InvalidOperationException("Agent Browser belongs to local Windows and WSL sessions.");

        switch (request.Tool)
        {
            case "browser_accounts":
            {
                var broker = await PasswordBrokerClient.SendAsync("accounts", cancellation: cancellation);
                var accounts = broker.TryGetProperty("accounts", out var accEl) ? accEl : ControlWire.Empty;
                return BrowserAutomation.Text(new { accounts });
            }

            case "browser_tabs":
            {
                return BrowserAutomation.Text(session.BrowserTabs
                    .Where(tab => tab.OwnerPaneId == owner)
                    .Select(tab => new
                    {
                        id = tab.Id,
                        url = tab.Url,
                        title = tab.Title,
                        needs_approval = tab.NeedsApproval
                    }));
            }

            case "browser_open":
            {
                var url = String(request.Arguments, "url")!;
                if (!BrowserPane.Allowed(url))
                    throw new InvalidOperationException("Use an HTTP or HTTPS address, or about:blank.");

                var model = new BrowserTabState { Url = url, OwnerPaneId = owner };
                var root = DockLayout.Ensure(session);
                var group = DockLayout.FindLeaf(root, ownerTab.Id) ?? DockLayout.FirstLeaf(root);
                session.BrowserTabs.Add(model);

                // Add as a background tab (select: false) so terminal keyboard focus is never stolen!
                var focusedBefore = Keyboard.FocusedElement;
                DockLayout.Add(session, model.Id, group, select: false);

                var created = Browser(session, model);
                Park(created);
                try
                {
                    await created.Open().WaitAsync(cancellation);
                    VerifyOwner();
                    RedrawSession(session);
                    if (focusedBefore is UIElement el && el.IsVisible)
                        el.Focus();
                    QueueSave();
                    return BrowserAutomation.Text(new { id = model.Id, url = model.Url, title = model.Title });
                }
                catch
                {
                    CloseDockTab(session, model.Id);
                    throw;
                }
            }
        }

        var tabId = Id(request.Arguments, "tab") ?? Guid.Empty;
        var target = session.BrowserTabs.FirstOrDefault(tab => tab.Id == tabId && tab.OwnerPaneId == owner)
                     ?? throw new InvalidOperationException("This agent does not own the requested tab.");

        if (request.Tool == "browser_close")
        {
            CloseDockTab(session, target.Id);
            return BrowserAutomation.Text(new { closed = target.Id });
        }

        void AuthorizeTab()
        {
            VerifyOwner();
            if (!session.BrowserTabs.Contains(target) || target.OwnerPaneId != owner)
                throw new InvalidOperationException("The tab no longer belongs to this agent.");
        }

        var page = Browser(session, target);
        if (page.View.Parent is null)
            Park(page);

        if (request.Tool == "browser_login")
        {
            var account = String(request.Arguments, "account")
                          ?? throw new InvalidDataException("Missing argument: account.");
            return await BrowserAutomation.PerformBrokerLogin(page, account, AuthorizeTab, cancellation);
        }

        return await BrowserAutomation.Act(page, request.Tool, request.Arguments, AuthorizeTab, cancellation);
    }
}
