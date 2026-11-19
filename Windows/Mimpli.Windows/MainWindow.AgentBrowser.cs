using System.IO;
using System.Text;
using Mimpli.Windows.Browser;
using Mimpli.Windows.Control;
using Mimpli.Windows.Terminal;
using Mimpli.Windows.Workspace;

namespace Mimpli.Windows;

internal sealed partial class MainWindow
{
    private readonly Dictionary<Guid, string> browserTokens = [];

    private ConsoleCommand ConfigureTerminal(ExecutionLocation location, PaneState pane, ConsoleCommand command)
    {
        if (location.Kind == HostKind.Ssh) return command;
        var environment = new Dictionary<string, string> { ["MIMPLI_PANE_ID"] = pane.Id.ToString(),
            ["TERM_PROGRAM"] = "Mimpli", ["COLORTERM"] = "truecolor",
            ["MIMPLI_BROWSER_TOKEN"] = "", ["MIMPLI_RESUME_THREAD"] = pane.CodexThread?.ToString() ?? "" };
        var shellRoot = Path.Combine(AppContext.BaseDirectory, "Shell");
        environment["MIMPLI_SHELL_ROOT"] = shellRoot;
        browserTokens.Remove(pane.Id);
        if (control is not null)
        {
            environment["MIMPLI_CONTROL_EXE"] = control.Executable;
            environment["MIMPLI_CONTROL_CONFIG"] = control.Registration;
            if (state.Preferences.AgentBrowser)
            {
                var token = ControlServer.Token();
                browserTokens[pane.Id] = token;
                environment["MIMPLI_BROWSER_TOKEN"] = token;
            }
            else environment["MIMPLI_BROWSER_TOKEN"] = "";
        }
        if (location.Kind == HostKind.Wsl)
        {
            if (skillInstaller is not null) _ = skillInstaller.Enroll(location);
            environment["WSLENV"] = WslEnvironment(environment.Keys);
            return command with
            {
                Arguments = ["--distribution", location.Distribution!, "--cd", location.Directory, "--exec", "/bin/sh", "-c",
                    "exec /bin/sh \"$MIMPLI_SHELL_ROOT/wsl-run.sh\""],
                Environment = environment
            };
        }
        var startup = Convert.ToBase64String(Encoding.Unicode.GetBytes(File.ReadAllText(Path.Combine(shellRoot, "mimpli.ps1"))));
        return command with
        {
            Arguments = ["-NoLogo", "-NoExit", "-EncodedCommand", startup],
            Environment = environment
        };
    }

    private static string WslEnvironment(IEnumerable<string> keys)
    {
        var existing = (Environment.GetEnvironmentVariable("WSLENV") ?? "").Split(':', StringSplitOptions.RemoveEmptyEntries)
            .Where(pair => !keys.Contains(pair.Split('/')[0], StringComparer.OrdinalIgnoreCase));
        var routed = keys.Select(key => key is "MIMPLI_CONTROL_EXE" or "MIMPLI_CONTROL_CONFIG" or "MIMPLI_SHELL_ROOT" ? key + "/p" : key);
        return string.Join(':', existing.Concat(routed));
    }

    private async Task<object> BrowserControl(Guid owner, ControlRequest request, CancellationToken cancellation)
    {
        ToolSchemas.Validate(ToolSchemas.Browser, request.Tool, request.Arguments);
        void Owner()
        {
            cancellation.ThrowIfCancellationRequested();
            if (!state.Preferences.AgentBrowser || !browserTokens.TryGetValue(owner, out var current) ||
                !ControlServer.Matches(request.Token, current) || panes.GetValueOrDefault(owner)?.Running != true)
                throw new InvalidOperationException("The agent browser connection has been revoked.");
        }
        Owner();
        var (session, ownerTab, _) = FindPane(owner);
        if (session.Location.Kind == HostKind.Ssh)
            throw new InvalidOperationException("Agent Browser belongs to local Windows and WSL sessions.");
        switch (request.Tool)
        {
            case "browser_accounts":
            case "browser_login":
                throw new InvalidOperationException("Connect a compatible Password for Agents companion to use saved accounts.");
            case "browser_tabs":
                return BrowserAutomation.Text(session.BrowserTabs.Where(tab => tab.OwnerPaneId == owner)
                    .Select(tab => new { id = tab.Id, url = tab.Url, title = tab.Title }));
            case "browser_open":
                var url = String(request.Arguments, "url")!;
                if (!BrowserPane.Allowed(url)) throw new InvalidOperationException("Use an HTTP or HTTPS address, or about:blank.");
                var model = new BrowserTabState { Url = url, OwnerPaneId = owner };
                var group = DockLayout.Find(DockLayout.Ensure(session), ownerTab.Id)!;
                session.BrowserTabs.Add(model);
                group.Tabs.Add(model.Id);
                var created = Browser(session, model);
                Park(created);
                try
                {
                    await created.Open().WaitAsync(cancellation);
                    Owner();
                    RedrawSession(session);
                    QueueSave();
                    return BrowserAutomation.Text(new { id = model.Id, url = model.Url, title = model.Title });
                }
                catch
                {
                    CloseDockTab(session, model.Id);
                    throw;
                }
        }

        var tabId = Id(request.Arguments, "tab") ?? Guid.Empty;
        var target = session.BrowserTabs.FirstOrDefault(tab => tab.Id == tabId && tab.OwnerPaneId == owner) ??
            throw new InvalidOperationException("This agent does not own the requested tab.");
        if (request.Tool == "browser_close")
        {
            CloseDockTab(session, target.Id);
            return BrowserAutomation.Text(new { closed = target.Id });
        }
        void Authorize()
        {
            Owner();
            if (!session.BrowserTabs.Contains(target) || target.OwnerPaneId != owner)
                throw new InvalidOperationException("The tab no longer belongs to this agent.");
        }
        var page = Browser(session, target);
        if (page.View.Parent is null) Park(page);
        return await BrowserAutomation.Act(page, request.Tool, request.Arguments, Authorize, cancellation);
    }
}
