using System.ComponentModel;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using Mimpli.Windows.Workspace;

namespace Mimpli.Windows.Terminal;

internal sealed class TerminalPane : IDisposable
{
    private readonly PaneState model;
    private readonly SessionState session;
    private readonly WorkspaceState workspace;
    private TerminalCanvas? canvas;
    private ConsoleProcess? process;
    private int generation;
    private bool disposed;
    private bool starting;
    private string previousTitle = "";
    private readonly ContentControl content = new();
    private readonly TextBlock status = new() { Margin = new Thickness(8, 4, 8, 4), TextWrapping = TextWrapping.Wrap };

    internal DockPanel View { get; } = new() { LastChildFill = true };
    internal Action? Changed { get; set; }
    internal Action? Focused { get; set; }
    internal Action<string>? Link { get; set; }
    internal Action? WhenOpened { get; set; }
    internal string Agent { get; private set; } = "";
    internal string AgentState { get; private set; } = "";
    internal string Title { get; private set; } = "";
    internal bool Running => process is not null;
    internal string Text(int lines) => canvas?.Engine.Text(lines) ?? "";

    internal TerminalPane(PaneState model, SessionState session, WorkspaceState workspace)
    {
        this.model = model;
        this.session = session;
        this.workspace = workspace;
        DockPanel.SetDock(status, Dock.Bottom);
        View.Children.Add(status);
        View.Children.Add(content);
        status.Visibility = Visibility.Collapsed;
        ShowOpen();
    }

    private void ShowOpen()
    {
        var open = new Button { Content = "Open terminal", HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center };
        open.Click += (_, _) => Activate();
        content.Content = open;
    }

    internal void Activate()
    {
        if (disposed) return;
        if (process is null && !starting) Start();
        else canvas?.Focus();
    }

    internal async void Start()
    {
        if (disposed || starting || process is not null) return;
        starting = true;
        var request = ++generation;
        var restored = session.Location with { Directory = model.Directory ?? session.Location.Directory };
        try
        {
            Report("");
            if (restored.Kind == HostKind.Ssh)
                await SshSessions.Prepare(restored.Connection(workspace.Connections));
            if (disposed || request != generation) return;
            canvas?.Engine.Dispose();
            previousTitle = "";
            var engine = new TerminalEngine(80, 24, workspace.Preferences.History);
            var surface = new TerminalCanvas(engine);
            canvas = surface;
            surface.SetAppearance(workspace.Preferences.Dark, workspace.Preferences.FontSize);
            surface.Input += Send;
            surface.GridResized += Resize;
            surface.OpenLink += address => Link?.Invoke(address);
            surface.Activated += () => Focused?.Invoke();
            content.Content = surface;
            var size = engine.State();
            process = ConsoleProcess.Start(restored.Shell(workspace.Connections, model.Id, model.CodexThread),
                size.Columns, size.Rows, bytes =>
                {
                    View.Dispatcher.Invoke(() => Receive(request, bytes), DispatcherPriority.Background);
                }, failure =>
                {
                    _ = View.Dispatcher.InvokeAsync(() => Exited(request, failure), DispatcherPriority.Background);
                });
            surface.Focus();
            WhenOpened?.Invoke();
            Changed?.Invoke();
        }
        catch (Exception error) when (error is InvalidOperationException or IOException or Win32Exception or
                                           DllNotFoundException or System.Runtime.InteropServices.ExternalException or TimeoutException)
        {
            Report(error.Message);
            ShowOpen();
        }
        finally
        {
            if (request == generation) starting = false;
        }
    }

    private void Receive(int request, ReadOnlyMemory<byte> bytes)
    {
        if (disposed || request != generation || canvas is not { } surface) return;
        var reply = surface.Engine.Feed(bytes.Span);
        if (reply is not null) process?.Send(reply);
        surface.Refresh();
        var engine = surface.Engine;
        var title = engine.Metadata(0);
        var agent = engine.Metadata(1);
        var state = engine.Metadata(2);
        if (title == previousTitle && agent == Agent && state == AgentState) return;
        previousTitle = title;
        Agent = agent;
        AgentState = state;
        if (title.StartsWith("codex | ", StringComparison.Ordinal))
        {
            var value = title[8..].Trim();
            if (Guid.TryParse(value, out var thread))
            {
                model.CodexThread = thread;
                Title = "";
            }
            else if (Regex.IsMatch(value, "^[0-9a-fA-F-]{24,35}\\.\\.\\.$"))
            {
                _ = ResolveThread(request, value[..^3]);
                Title = "";
            }
            else Title = value;
            if (Agent.Length == 0) Agent = "codex";
        }
        else if (agent == "codex" || agent == "claude") Title = title;
        else
        {
            model.CodexThread = null;
            Title = "";
        }
        Changed?.Invoke();
    }

    private async Task ResolveThread(int request, string prefix)
    {
        var target = session.Location with { Directory = model.Directory ?? session.Location.Directory };
        var thread = await CodexThreads.Resolve(target, workspace.Connections, prefix);
        if (disposed || request != generation || previousTitle != $"codex | {prefix}..." || thread is null) return;
        model.CodexThread = thread;
        Changed?.Invoke();
    }

    private void Exited(int request, Exception? error)
    {
        if (request != generation || disposed) return;
        process = null;
        starting = false;
        model.CodexThread = null;
        Agent = AgentState = Title = "";
        Report(error?.Message ?? "Terminal closed.");
        ShowOpen();
        Changed?.Invoke();
    }

    internal void Send(string text)
    {
        if (process is null) return;
        if (!process.Send(Encoding.UTF8.GetBytes(text))) Report("The terminal input buffer is full.");
    }

    internal void Copy() => canvas?.CopySelection();
    internal void Paste() => canvas?.Paste();
    internal void Appearance() => canvas?.SetAppearance(workspace.Preferences.Dark, workspace.Preferences.FontSize);

    private void Resize(int columns, int rows)
    {
        try { process?.Resize(columns, rows); }
        catch (System.Runtime.InteropServices.ExternalException error) { Report(error.Message); }
    }

    private void Report(string message)
    {
        status.Text = message;
        status.Visibility = message.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    internal void Stop(bool preserveConversation = false)
    {
        generation++;
        starting = false;
        process?.Dispose();
        process = null;
        if (!preserveConversation) model.CodexThread = null;
        Agent = AgentState = Title = "";
        canvas?.Engine.Dispose();
        canvas = null;
        Report("");
        ShowOpen();
        Changed?.Invoke();
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        Stop(preserveConversation: true);
    }
}
